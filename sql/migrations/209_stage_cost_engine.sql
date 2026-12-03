-- 209: Stage cost engine — drafts, approval gates, transfers and period variances (#260), weighted average.
--
-- Design (owner-approved at f3b13b95, merged through #340 as 05e80392): docs/db/STAGE_COST_ENGINE_208_DESIGN.md
-- ("208" is the design name; the SQL file takes 209 by the owner's numbering decision of 2026-12-03, because
-- migration 208 is the 207 local-date fix of #341). Runbook: docs/db/STAGE_COST_ENGINE_209_RUNBOOK.md.
-- Contract and numbers: docs/db/STAGE_COSTING_260_CONTRACT.md and docs/db/stage-cost-208/reference_208.py, which
-- wraps docs/db/stage-costing-260/reference_calculator.py. The acceptance suite compares this engine with that
-- reference to the halala (scripts/ci/fresh-db/gen_209_parity_cases.py).
--
-- Owner decisions implemented here:
--   D1 = 2  scrap_factor never enters cost; a stage that has both a scrap rule and a snapshot line with scrap_factor > 0
--           gets the non-blocking warning STAGE_COST_LOSS_BOUNDARY_REVIEW.
--   D2 = 1  normal spoilage = rate x good units that passed the inspection point (completed + ending WIP past it).
--   D3 = 1  a draft always saves; approval is refused with STAGE_COST_SCRAP_POLICY_UNSET when spoiled units exist and
--           no rule applies at any level; a 0% rule is an explicit rule.
--   D4 = 2  a category with non-zero cost and zero equivalent units becomes a period variance (pending), which needs a
--           mapped MFG_PERIOD_VARIANCE account, a classification with a reason and an explicit approval. Auto-accept is
--           disabled: no threshold; 0.01 SAR stays pending like 500. A negative category cost is refused
--           (STAGE_COST_NEGATIVE_COST), never turned into a variance.
--   C7      a draft saves with an unclassified issue variance; approval needs every M207 key of the stage classified AT
--           THE END OF THE CALCULATION PERIOD (cumulative expected and net up to it). A classification binds the key,
--           the period and the reviewed pair (an M207 classification, which has no period, binds the key and the pair).
--   R1      one scrap rule, the one in force at the period end in the org calendar; its id and version are stored.
--   R2      a dated end-of-period count per (order, stage, period), approved by someone else; zero is a count, absence
--           refuses the draft (STAGE_COST_PERIOD_COUNT_MISSING).
--   R3      explicit start records (into the order's first stage) and transfer records (between stages), each approved by
--           someone else; a transfer draws from completed-output layers, oldest first; the rest stays held in its layer.
--   R4      the period-variance approver and the calculation approver are not the drafter; one person may hold both keys
--           and each approval is its own row.
--   R5      per-organization period-variance classification list, empty when applied; classify and approve are separate.
--   R6      209 reads stage_wip_log (material reconciliation, period bounds) and never writes it or stage_costs.
-- Out of scope (left fail-closed or not built): the late-posting period choice (group E) — a calculation that would need
-- it is refused with STAGE_COST_LATE_PERIOD_UNDECIDED; GL, posting and completion (#230); FIFO
-- (STAGE_COST_FIFO_UNSUPPORTED); salvage value; OPEN-208-1..3.
--
-- Object names carry the suffix _209 (the migration number), as 204-208 do; the design's "_208" names map one to one
-- (rpc_calculate_stage_cost_208 -> rpc_calculate_stage_cost_209, and so on). See the runbook §2.
--
-- Additive except one CREATE OR REPLACE of public.create_role_from_template (the two explicit-grant keys join the
-- exact-name-only list, as M196/M199/M201/M205/M207 did), whose current body is fingerprinted in the preflight.
-- No 204-208 function, table, trigger or grant changes. No GL, no stock movement, no stage_wip_log write.
--
-- Transaction: runner-owned. Apply with psql --single-transaction; the file has no BEGIN/COMMIT.
SET LOCAL lock_timeout = '10s';

DO $preflight$
BEGIN
  IF to_regclass('wardah_internal.mfg_stage_cost_calcs_209') IS NOT NULL THEN
    RAISE EXCEPTION 'M209_ALREADY_APPLIED';
  END IF;
  IF to_regprocedure('wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone)') IS NULL
     OR to_regclass('wardah_internal.mfg_issue_movements_207') IS NULL
     OR to_regclass('wardah_internal.mfg_production_records_206') IS NULL
     OR to_regprocedure('wardah_internal.mfg_cost_policy_compute_205(uuid,uuid,uuid,jsonb,numeric)') IS NULL
     OR to_regprocedure('wardah_internal.mfg_issue_require_explicit_207(uuid,text)') IS NULL
     OR to_regprocedure('wardah_internal.mfg_issue_current_records_207(uuid)') IS NULL
     OR to_regprocedure('wardah_internal.mfg_issue_lines_207(uuid)') IS NULL
     OR to_regprocedure('wardah_internal.mfg_issue_lock_keys_207(uuid,uuid,uuid,uuid[])') IS NULL
     OR to_regprocedure('wardah_internal.manufacturing_settings_can_update_201(uuid)') IS NULL THEN
    RAISE EXCEPTION 'M209_REQUIRES_M208';
  END IF;
  IF EXISTS (SELECT 1 FROM public.permissions
             WHERE permission_key LIKE 'manufacturing.costing.%'
                OR permission_key LIKE 'manufacturing.period_variances.%'
                OR permission_key LIKE 'manufacturing.stage_counts.%'
                OR permission_key LIKE 'manufacturing.stage_moves.%') THEN
    RAISE EXCEPTION 'M209_PERMISSION_KEYS_PRESENT';
  END IF;
  -- The M207 body of create_role_from_template, edited in section 1b.
  IF (SELECT md5(prosrc) FROM pg_proc
      WHERE oid = to_regprocedure('public.create_role_from_template(uuid,uuid,character varying,uuid)'))
     IS DISTINCT FROM '3cba26961507de125836636957364f79' THEN
    RAISE EXCEPTION 'M209_FROZEN_M207_TEMPLATE_DRIFT';
  END IF;
  -- The weighted-average method is the only one 204 stores; FIFO stays refused here (defensive).
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'mfg_cost_policy_versions_stage_costing_method_check'
                 AND conrelid = 'wardah_internal.mfg_cost_policy_versions'::regclass) THEN
    RAISE EXCEPTION 'M209_REQUIRES_M204_METHOD_CHECK';
  END IF;
END
$preflight$;

-- ---------------------------------------------------------------------------
-- 1. Permission catalog. Ordinary keys go through has_permission; the two period-variance keys are checked
--    by an explicit grant only (no Org Admin or Super Admin bypass), as M207 checks material_variances.classify.
-- ---------------------------------------------------------------------------
INSERT INTO public.permissions(module_id,resource,resource_ar,action,action_ar,
  permission_key,description,description_ar)
SELECT m.id,v.resource,v.resource_ar,v.action,v.action_ar,v.key,v.description,v.description_ar
FROM public.modules m CROSS JOIN (VALUES
  ('costing','تكلفة المراحل','calculate','حساب',
   'manufacturing.costing.calculate',
   'Calculate and save a stage cost draft for an order stage and period',
   'حساب مسودة تكلفة مرحلة لأمر وفترة وحفظها'),
  ('costing','تكلفة المراحل','approve','اعتماد',
   'manufacturing.costing.approve',
   'Approve a stage cost calculation saved by someone else',
   'اعتماد حساب تكلفة مرحلة حفظه غيرك'),
  ('period_variances','فروق الفترة','classify','تصنيف',
   'manufacturing.period_variances.classify',
   'Classify a stage period variance (cost with zero equivalent units) and record why it is charged to the period (explicit grant only)',
   'تصنيف فرق فترة مرحلة (تكلفة بلا وحدات مكافئة) وتسجيل سبب تحميلها على الفترة (منح صريح فقط)'),
  ('period_variances','فروق الفترة','approve','اعتماد',
   'manufacturing.period_variances.approve',
   'Explicitly approve a classified stage period variance (explicit grant only)',
   'الاعتماد الصريح لفرق فترة مرحلة مصنّف (منح صريح فقط)'),
  ('stage_counts','عدّ نهاية الفترة','record','تسجيل',
   'manufacturing.stage_counts.record',
   'Record the dated end-of-period count of an order stage (units and completion percentages)',
   'تسجيل عدّ نهاية الفترة المؤرخ لمرحلة أمر (الوحدات ونسب الإتمام)'),
  ('stage_counts','عدّ نهاية الفترة','approve','اعتماد',
   'manufacturing.stage_counts.approve',
   'Approve or reject an end-of-period count recorded by someone else',
   'اعتماد عدّ نهاية فترة سجّله غيرك أو رفضه'),
  ('stage_moves','سجلات البدء والنقل','record','تسجيل',
   'manufacturing.stage_moves.record',
   'Record units started into the first stage or moved between stages of an order',
   'تسجيل وحدات بدأت في المرحلة الأولى أو نُقلت بين مراحل أمر'),
  ('stage_moves','سجلات البدء والنقل','approve','اعتماد',
   'manufacturing.stage_moves.approve',
   'Approve or reject a start or transfer record recorded by someone else',
   'اعتماد سجل بدء أو نقل سجّله غيرك أو رفضه')
) v(resource,resource_ar,action,action_ar,key,description,description_ar)
WHERE m.name = 'manufacturing';

-- ---------------------------------------------------------------------------
-- 1b. Template expansion: the two explicit-grant keys join the exact-name-only list (design §7.3). The body is the
--     M207 body (pinned in the preflight) with exactly two edits; owner, ACL, SECURITY DEFINER and search_path are
--     those of the existing function (CREATE OR REPLACE from its own pg_get_functiondef).
-- ---------------------------------------------------------------------------
DO $template$
DECLARE
  c_sig CONSTANT text := 'public.create_role_from_template(uuid,uuid,character varying,uuid)';
  c_list_old CONSTANT text := E'''manufacturing.material_variances.classify'')';
  c_list_new CONSTANT text := E'''manufacturing.material_variances.classify'',\n                 ''manufacturing.period_variances.classify'',\n                 ''manufacturing.period_variances.approve'')';
  c_note_old CONSTANT text := E'-- Preserve the M175 audit record; M196, M199, M201, M205 and M207 only\n    -- narrow template expansion above.';
  c_note_new CONSTANT text := E'-- Preserve the M175 audit record; M196, M199, M201, M205, M207 and M209\n    -- only narrow template expansion above.';
  v_src text;
  v_new text;
  v_def text;
BEGIN
  SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(c_sig);
  IF (length(v_src) - length(replace(v_src, c_list_old, ''))) / length(c_list_old) <> 1
     OR (length(v_src) - length(replace(v_src, c_note_old, ''))) / length(c_note_old) <> 1
     OR (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M209_TEMPLATE_BODY_UNEXPECTED';
  END IF;
  v_new := replace(replace(v_src, c_list_old, c_list_new), c_note_old, c_note_new);
  EXECUTE replace(v_def, v_src, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(c_sig)) IS DISTINCT FROM v_new THEN
    RAISE EXCEPTION 'M209_TEMPLATE_BODY_NOT_WRITTEN';
  END IF;
END
$template$;

-- ---------------------------------------------------------------------------
-- 2. Storage (wardah_internal, no client privileges; the RPCs are the only path). History is append-only;
--    workflow tables allow only their forward status transitions.
-- ---------------------------------------------------------------------------

-- §5.2 / R1: scrap rules at five levels; the most specific level applies whole; one version per (level, key, date).
CREATE TABLE wardah_internal.mfg_scrap_rules_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  level text NOT NULL CHECK (level IN ('bom_stage','bom_version','item','item_category','company')),
  bom_id uuid REFERENCES public.bom_headers(id) ON DELETE RESTRICT,
  stage_id uuid REFERENCES public.manufacturing_stages(id) ON DELETE RESTRICT,
  item_id uuid REFERENCES public.items(id) ON DELETE RESTRICT,
  category_id uuid REFERENCES public.categories(id) ON DELETE RESTRICT,
  rule_key text NOT NULL,
  rate_pct numeric(9,6) NOT NULL CHECK (rate_pct >= 0 AND rate_pct <= 100),
  inspection_pct numeric(5,2) NOT NULL CHECK (inspection_pct >= 0 AND inspection_pct <= 100),
  denominator text NOT NULL DEFAULT 'good_passing_inspection' CHECK (denominator = 'good_passing_inspection'),
  unit text NOT NULL DEFAULT 'stage_output' CHECK (unit = 'stage_output'),
  effective_from date NOT NULL,
  version_no integer NOT NULL CHECK (version_no > 0),
  reason text NOT NULL CHECK (length(btrim(reason)) > 0),
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key),
  UNIQUE (org_id, level, rule_key, effective_from),
  UNIQUE (org_id, level, rule_key, version_no),
  CHECK ((level = 'bom_stage') = (bom_id IS NOT NULL AND stage_id IS NOT NULL)
         OR level = 'bom_version'),
  CHECK (level <> 'bom_version' OR (bom_id IS NOT NULL AND stage_id IS NULL)),
  CHECK ((level = 'item') = (item_id IS NOT NULL)),
  CHECK ((level = 'item_category') = (category_id IS NOT NULL)),
  CHECK (level <> 'company' OR (bom_id IS NULL AND stage_id IS NULL AND item_id IS NULL AND category_id IS NULL))
);

-- R2: end-of-period counts. Zero units is a count. A correction is a new count that names the one it replaces.
CREATE TABLE wardah_internal.mfg_stage_period_counts_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  stage_id uuid NOT NULL REFERENCES public.manufacturing_stages(id) ON DELETE RESTRICT,
  period_start date NOT NULL CHECK (extract(day FROM period_start) = 1),
  units numeric NOT NULL CHECK (units >= 0),
  material_pct numeric(5,2) NOT NULL CHECK (material_pct >= 0 AND material_pct <= 100),
  conversion_pct numeric(5,2) NOT NULL CHECK (conversion_pct >= 0 AND conversion_pct <= 100),
  counted_on date NOT NULL,
  replaces_count_id uuid REFERENCES wardah_internal.mfg_stage_period_counts_209(id) ON DELETE RESTRICT,
  note text,
  status text NOT NULL DEFAULT 'recorded' CHECK (status IN ('recorded','approved','rejected')),
  recorded_by uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT now(),
  decided_by uuid,
  decided_at timestamptz,
  decision_reason text,
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key),
  CHECK (status = 'recorded' OR (decided_by IS NOT NULL AND decided_at IS NOT NULL)),
  CHECK (status <> 'approved' OR decided_by <> recorded_by),
  CHECK (replaces_count_id IS DISTINCT FROM id)
);
-- One original approved count per key; a count is replaced by at most one approved count.
CREATE UNIQUE INDEX mfg_stage_period_counts_209_one_original ON wardah_internal.mfg_stage_period_counts_209
  (mo_id, stage_id, period_start) WHERE status = 'approved' AND replaces_count_id IS NULL;
CREATE UNIQUE INDEX mfg_stage_period_counts_209_one_replacement ON wardah_internal.mfg_stage_period_counts_209
  (replaces_count_id) WHERE status = 'approved' AND replaces_count_id IS NOT NULL;

-- R3: start records (into the first stage) and transfer records (between stages).
CREATE TABLE wardah_internal.mfg_stage_moves_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  kind text NOT NULL CHECK (kind IN ('start','transfer')),
  from_stage_id uuid REFERENCES public.manufacturing_stages(id) ON DELETE RESTRICT,
  to_stage_id uuid NOT NULL REFERENCES public.manufacturing_stages(id) ON DELETE RESTRICT,
  period_start date NOT NULL CHECK (extract(day FROM period_start) = 1),
  units numeric NOT NULL CHECK (units > 0),
  moved_on date NOT NULL,
  note text,
  status text NOT NULL DEFAULT 'recorded' CHECK (status IN ('recorded','approved','rejected')),
  recorded_by uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT now(),
  decided_by uuid,
  decided_at timestamptz,
  decision_reason text,
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key),
  CHECK ((kind = 'start') = (from_stage_id IS NULL)),
  CHECK (from_stage_id IS DISTINCT FROM to_stage_id),
  CHECK (status = 'recorded' OR (decided_by IS NOT NULL AND decided_at IS NOT NULL)),
  CHECK (status <> 'approved' OR decided_by <> recorded_by)
);
CREATE INDEX mfg_stage_moves_209_to ON wardah_internal.mfg_stage_moves_209 (mo_id, to_stage_id, period_start);

-- Contract §9-§10: calculation versions. One current (not superseded) version per (order, stage, period).
CREATE TABLE wardah_internal.mfg_stage_cost_calcs_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  stage_id uuid NOT NULL REFERENCES public.manufacturing_stages(id) ON DELETE RESTRICT,
  period_start date NOT NULL,
  period_end date NOT NULL,
  stage_wip_log_id uuid NOT NULL,
  version_no integer NOT NULL CHECK (version_no > 0),
  state text NOT NULL DEFAULT 'calculated' CHECK (state IN ('calculated','approved','posted','stale','superseded')),
  outputs_state text NOT NULL CHECK (outputs_state IN ('computed','pending_scrap_rule')),
  logic_version text NOT NULL,
  fingerprint text NOT NULL,
  inputs jsonb NOT NULL,
  outputs jsonb NOT NULL,
  warnings jsonb NOT NULL DEFAULT '[]'::jsonb,
  units_completed numeric NOT NULL CHECK (units_completed >= 0),
  scrap_rule_id uuid REFERENCES wardah_internal.mfg_scrap_rules_209(id) ON DELETE RESTRICT,
  scrap_rule_version integer,
  count_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_period_counts_209(id) ON DELETE RESTRICT,
  policy_version_id uuid NOT NULL,
  calculated_by uuid NOT NULL,
  calculated_at timestamptz NOT NULL DEFAULT now(),
  idempotency_key uuid NOT NULL,
  approved_by uuid,
  approved_at timestamptz,
  approve_idempotency_key uuid,
  stale_at timestamptz,
  stale_reason text,
  superseded_at timestamptz,
  superseded_by uuid REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id) ON DELETE RESTRICT,
  UNIQUE (org_id, idempotency_key),
  UNIQUE (org_id, approve_idempotency_key),
  UNIQUE (mo_id, stage_id, period_start, version_no),
  CHECK ((approved_by IS NULL) = (approved_at IS NULL)),
  CHECK (state NOT IN ('approved','posted') OR (approved_by IS NOT NULL AND approved_by <> calculated_by)),
  CHECK ((scrap_rule_id IS NULL) = (scrap_rule_version IS NULL))
);
CREATE UNIQUE INDEX mfg_stage_cost_calcs_209_current ON wardah_internal.mfg_stage_cost_calcs_209 (mo_id, stage_id, period_start)
  WHERE state <> 'superseded';

-- The source calculation versions a version depends on (beginning WIP; every transfer line it consumed).
CREATE TABLE wardah_internal.mfg_stage_cost_calc_sources_209 (
  calc_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id) ON DELETE RESTRICT,
  source_calc_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id) ON DELETE RESTRICT,
  kind text NOT NULL CHECK (kind IN ('beginning','transfer')),
  PRIMARY KEY (calc_id, source_calc_id, kind),
  CHECK (calc_id <> source_calc_id)
);
CREATE INDEX mfg_stage_cost_calc_sources_209_source ON wardah_internal.mfg_stage_cost_calc_sources_209 (source_calc_id);

-- Loading lines (labor and each pool per work center, from the pinned policy) and the output split by component.
CREATE TABLE wardah_internal.mfg_stage_cost_lines_209 (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  calc_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id) ON DELETE RESTRICT,
  line_kind text NOT NULL CHECK (line_kind IN ('load','output')),
  category text NOT NULL CHECK (category IN ('transferred_in','material','conversion')),
  output text CHECK (output IN ('to','abnormal','ewip')),
  origin_stage_id uuid NOT NULL,
  component text NOT NULL,
  amount_cents bigint NOT NULL CHECK (amount_cents >= 0),
  work_center_id uuid,
  policy_version_id uuid,
  hours jsonb,
  CHECK ((line_kind = 'output') = (output IS NOT NULL)),
  CHECK ((line_kind = 'load') = (work_center_id IS NOT NULL AND policy_version_id IS NOT NULL))
);
CREATE INDEX mfg_stage_cost_lines_209_calc ON wardah_internal.mfg_stage_cost_lines_209 (calc_id);

-- Contract §6: the completed-output layer, keyed (origin stage, category, component); Σ = completed amount.
CREATE TABLE wardah_internal.mfg_stage_cost_layers_209 (
  calc_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id) ON DELETE RESTRICT,
  origin_stage_id uuid NOT NULL,
  origin_seq integer NOT NULL,
  category text NOT NULL CHECK (category IN ('transferred_in','material','conversion')),
  component text NOT NULL,
  amount_cents bigint NOT NULL CHECK (amount_cents >= 0),
  PRIMARY KEY (calc_id, origin_stage_id, category, component)
);

-- Contract §6 / R3: one line per (transfer record, source layer version, receiving version).
CREATE TABLE wardah_internal.mfg_stage_transfer_lines_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  move_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_moves_209(id) ON DELETE RESTRICT,
  source_calc_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id) ON DELETE RESTRICT,
  receiving_calc_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id) ON DELETE RESTRICT,
  seq integer NOT NULL,
  units numeric NOT NULL CHECK (units > 0),
  components jsonb NOT NULL,
  total_cents bigint NOT NULL CHECK (total_cents >= 0),
  UNIQUE (move_id, source_calc_id, receiving_calc_id)
);
CREATE INDEX mfg_stage_transfer_lines_209_source ON wardah_internal.mfg_stage_transfer_lines_209 (source_calc_id);

-- §7.6: issue-variance classifications bound to (M207 key, period, reviewed pair).
CREATE TABLE wardah_internal.mfg_issue_period_classifications_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  key_id uuid NOT NULL REFERENCES wardah_internal.mfg_issue_keys_207(id) ON DELETE RESTRICT,
  period_start date NOT NULL CHECK (extract(day FROM period_start) = 1),
  expected_qty numeric NOT NULL,
  net_qty numeric NOT NULL,
  reason_id uuid NOT NULL REFERENCES wardah_internal.mfg_issue_variance_reasons_207(id) ON DELETE RESTRICT,
  note text,
  classified_by uuid NOT NULL,
  classified_at timestamptz NOT NULL DEFAULT now(),
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key),
  CHECK (expected_qty <> net_qty)
);
CREATE INDEX mfg_issue_period_classifications_209_key ON wardah_internal.mfg_issue_period_classifications_209 (key_id, period_start);

-- D4 / R4 / R5: period variances, the org's classification list (empty when applied), classifications, approvals.
CREATE TABLE wardah_internal.mfg_stage_period_variances_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  calc_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id) ON DELETE RESTRICT,
  category text NOT NULL CHECK (category IN ('transferred_in','material','conversion')),
  amount_cents bigint NOT NULL CHECK (amount_cents > 0),
  components jsonb NOT NULL,
  UNIQUE (calc_id, category)
);
CREATE TABLE wardah_internal.mfg_stage_period_variance_reasons_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  code text NOT NULL CHECK (length(btrim(code)) > 0),
  label text NOT NULL CHECK (length(btrim(label)) > 0),
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (org_id, code)
);
CREATE TABLE wardah_internal.mfg_stage_period_variance_classifications_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  variance_id uuid NOT NULL UNIQUE REFERENCES wardah_internal.mfg_stage_period_variances_209(id) ON DELETE RESTRICT,
  reason_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_period_variance_reasons_209(id) ON DELETE RESTRICT,
  reason_text text NOT NULL CHECK (length(btrim(reason_text)) > 0),
  classified_by uuid NOT NULL,
  classified_at timestamptz NOT NULL DEFAULT now(),
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key)
);
CREATE TABLE wardah_internal.mfg_stage_period_variance_approvals_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  variance_id uuid NOT NULL UNIQUE REFERENCES wardah_internal.mfg_stage_period_variances_209(id) ON DELETE RESTRICT,
  amount_cents bigint NOT NULL CHECK (amount_cents > 0),
  approved_by uuid NOT NULL,
  approved_at timestamptz NOT NULL DEFAULT now(),
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key)
);

-- Every calculate request, by idempotency key, with the version it returned: a new version, or the current one when
-- the inputs did not change. A replayed key returns the version it first returned, even after the inputs change.
CREATE TABLE wardah_internal.mfg_stage_cost_calc_requests_209 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL,
  stage_id uuid NOT NULL,
  period_start date NOT NULL,
  calc_id uuid NOT NULL REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id) ON DELETE RESTRICT,
  created_new boolean NOT NULL,
  requested_by uuid NOT NULL,
  requested_at timestamptz NOT NULL DEFAULT now(),
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key)
);

REVOKE ALL ON wardah_internal.mfg_scrap_rules_209, wardah_internal.mfg_stage_period_counts_209,
  wardah_internal.mfg_stage_moves_209, wardah_internal.mfg_stage_cost_calcs_209,
  wardah_internal.mfg_stage_cost_calc_sources_209, wardah_internal.mfg_stage_cost_lines_209,
  wardah_internal.mfg_stage_cost_layers_209, wardah_internal.mfg_stage_transfer_lines_209,
  wardah_internal.mfg_issue_period_classifications_209, wardah_internal.mfg_stage_period_variances_209,
  wardah_internal.mfg_stage_period_variance_reasons_209, wardah_internal.mfg_stage_period_variance_classifications_209,
  wardah_internal.mfg_stage_period_variance_approvals_209, wardah_internal.mfg_stage_cost_calc_requests_209
  FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON TABLE wardah_internal.mfg_stage_cost_calcs_209 IS
  'Migration 209 (#260): stage cost calculation versions (weighted average). See docs/db/STAGE_COST_ENGINE_209_RUNBOOK.md.';
COMMENT ON TABLE wardah_internal.mfg_stage_period_counts_209 IS
  'Migration 209 (R2): dated end-of-period counts; zero is a count, absence refuses the draft.';
COMMENT ON TABLE wardah_internal.mfg_stage_moves_209 IS
  'Migration 209 (R3): start records into the first stage and transfer records between stages.';

-- History never changes.
CREATE FUNCTION wardah_internal.mfg_sc_append_only_209()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $fn$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_HISTORY_IMMUTABLE: ' || TG_TABLE_NAME;
END
$fn$;

-- Counts and moves: only recorded -> approved | rejected, and only the decision columns change.
CREATE FUNCTION wardah_internal.mfg_sc_decision_only_209()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $fn$
DECLARE
  c_cols CONSTANT text[] := ARRAY['status','decided_by','decided_at','decision_reason'];
BEGIN
  IF TG_OP = 'UPDATE' AND (to_jsonb(NEW) - c_cols) = (to_jsonb(OLD) - c_cols)
     AND OLD.status = 'recorded' AND NEW.status IN ('approved','rejected') THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_HISTORY_IMMUTABLE: ' || TG_TABLE_NAME;
END
$fn$;

-- Calculation versions: only their state columns change, forward only (contract §10).
CREATE FUNCTION wardah_internal.mfg_sc_calc_state_only_209()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $fn$
DECLARE
  c_cols CONSTANT text[] := ARRAY['state','approved_by','approved_at','approve_idempotency_key','stale_at','stale_reason',
                                  'superseded_at','superseded_by'];
BEGIN
  IF TG_OP = 'UPDATE' AND (to_jsonb(NEW) - c_cols) = (to_jsonb(OLD) - c_cols)
     AND ((OLD.state = 'calculated' AND NEW.state IN ('approved','stale','superseded'))
       OR (OLD.state = 'approved' AND NEW.state IN ('posted','stale','superseded'))
       OR (OLD.state = 'stale' AND NEW.state = 'superseded')
       -- the superseding version is named once, right after it is written (it cannot exist before the old one leaves
       -- the current-version index)
       OR (OLD.state = 'superseded' AND NEW.state = 'superseded' AND OLD.superseded_by IS NULL AND NEW.superseded_by IS NOT NULL
           AND NEW.superseded_at = OLD.superseded_at))
     AND (OLD.approved_by IS NULL OR (NEW.approved_by = OLD.approved_by AND NEW.approved_at = OLD.approved_at)) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_HISTORY_IMMUTABLE: ' || TG_TABLE_NAME;
END
$fn$;

CREATE TRIGGER mfg_scrap_rules_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_scrap_rules_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_stage_period_counts_209_workflow BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_period_counts_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_decision_only_209();
CREATE TRIGGER mfg_stage_moves_209_workflow BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_moves_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_decision_only_209();
CREATE TRIGGER mfg_stage_cost_calcs_209_state BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_cost_calcs_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_calc_state_only_209();
CREATE TRIGGER mfg_stage_cost_calc_sources_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_cost_calc_sources_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_stage_cost_lines_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_cost_lines_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_stage_cost_layers_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_cost_layers_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_stage_transfer_lines_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_transfer_lines_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_issue_period_classifications_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_issue_period_classifications_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_stage_period_variances_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_period_variances_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_stage_period_variance_reasons_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_period_variance_reasons_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_stage_period_variance_classifications_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_period_variance_classifications_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_stage_period_variance_approvals_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_period_variance_approvals_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();
CREATE TRIGGER mfg_stage_cost_calc_requests_209_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_stage_cost_calc_requests_209
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_sc_append_only_209();

-- ---------------------------------------------------------------------------
-- 3. The arithmetic (contract §4-§6), pure and exact. Amounts are integer cents (halalas); unit counts and
--    percentages are exact numerics. Every exact output is a ratio of two exact numerics over a COMMON
--    denominator, so floor (div) and remainder (mod) are exact and the largest-remainder order is the
--    reference calculator's order. Percentages are scaled by multiplying by 0.01 (exact), never by dividing.
-- ---------------------------------------------------------------------------

-- Largest remainder: split integer p_total into integers that follow p_num[i] / p_den (Σ p_num = p_total * p_den):
-- floor each, then one more unit to the largest remainders, ties to the earlier position.
CREATE FUNCTION wardah_internal.mfg_sc_lr_209(p_total numeric, p_num numeric[], p_den numeric)
RETURNS numeric[] LANGUAGE plpgsql IMMUTABLE SET search_path = ''
AS $fn$
DECLARE
  n integer := COALESCE(cardinality(p_num), 0);
  v_base numeric[] := '{}';
  v_rem numeric[] := '{}';
  v_rest numeric;
  v_i integer;
  v_k integer;
BEGIN
  IF p_den IS NULL OR p_den <= 0 OR p_total IS NULL OR p_total < 0 OR p_total <> trunc(p_total) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_ROUNDING_INVALID';
  END IF;
  FOR v_i IN 1..n LOOP
    IF p_num[v_i] IS NULL OR p_num[v_i] < 0 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_ROUNDING_INVALID';
    END IF;
    v_base[v_i] := div(p_num[v_i], p_den);
    v_rem[v_i] := mod(p_num[v_i], p_den);
  END LOOP;
  IF (SELECT COALESCE(sum(x), 0) FROM unnest(p_num) x) <> p_total * p_den THEN
    RAISE EXCEPTION USING ERRCODE = 'XX000', MESSAGE = 'STAGE_COST_ROUNDING_SUM';
  END IF;
  v_rest := p_total - (SELECT COALESCE(sum(x), 0) FROM unnest(v_base) x);
  IF v_rest < 0 OR v_rest > n THEN
    RAISE EXCEPTION USING ERRCODE = 'XX000', MESSAGE = 'STAGE_COST_ROUNDING_SUM';
  END IF;
  FOR v_k IN
    SELECT o FROM generate_series(1, n) o ORDER BY v_rem[o] DESC, o LIMIT v_rest::integer
  LOOP
    IF v_rem[v_k] <= 0 THEN
      RAISE EXCEPTION USING ERRCODE = 'XX000', MESSAGE = 'STAGE_COST_ROUNDING_SUM';
    END IF;
    v_base[v_k] := v_base[v_k] + 1;
  END LOOP;
  RETURN v_base;
END
$fn$;

-- Matrix rounding (contract §4.2): rows in order; each row except the last follows the remaining column amounts
-- (largest remainder); the last row takes what remains. All cells >= 0; a zero row is all zeros.
CREATE FUNCTION wardah_internal.mfg_sc_matrix_209(p_rows numeric[], p_cols numeric[])
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = ''
AS $fn$
DECLARE
  nr integer := COALESCE(cardinality(p_rows), 0);
  nc integer := COALESCE(cardinality(p_cols), 0);
  v_rem numeric[] := COALESCE(p_cols, '{}');
  v_row numeric[];
  v_num numeric[];
  v_s numeric;
  v_out jsonb := '[]'::jsonb;
  i integer;
  j integer;
BEGIN
  IF (SELECT COALESCE(sum(x), 0) FROM unnest(p_rows) x) <> (SELECT COALESCE(sum(x), 0) FROM unnest(p_cols) x) THEN
    RAISE EXCEPTION USING ERRCODE = 'XX000', MESSAGE = 'STAGE_COST_ROUNDING_SUM';
  END IF;
  FOR i IN 1..nr LOOP
    IF i = nr THEN
      v_row := v_rem;
    ELSIF p_rows[i] = 0 OR nc = 0 THEN
      v_row := array_fill(0::numeric, ARRAY[nc]);
    ELSE
      v_s := (SELECT sum(x) FROM unnest(v_rem) x);
      v_num := '{}';
      FOR j IN 1..nc LOOP
        v_num[j] := p_rows[i] * v_rem[j];
      END LOOP;
      v_row := wardah_internal.mfg_sc_lr_209(p_rows[i], v_num, v_s);
    END IF;
    FOR j IN 1..nc LOOP
      v_rem[j] := v_rem[j] - v_row[j];
      IF v_rem[j] < 0 OR v_row[j] < 0 THEN
        RAISE EXCEPTION USING ERRCODE = 'XX000', MESSAGE = 'STAGE_COST_ROUNDING_SUM';
      END IF;
    END LOOP;
    v_out := v_out || jsonb_build_array(to_jsonb(COALESCE(v_row, '{}'::numeric[])));
  END LOOP;
  RETURN v_out;
END
$fn$;

-- One stage, one period, weighted average (reference_calculator.stage_wa, revision 3). Input:
--   {"units": {"bwip","received","completed","ewip","spoiled"}, "normal_rate_pct", "inspection_pct", "conv_ewip_pct",
--    "groups": [{"g": "transferred_in"|"material"|"conversion", "ewip_pct", "spoil_pct",
--                "components": [{"key": {...}, "cents": n}, ...]  -- already in component order
--   }]}
-- Output: units (with normal, abnormal, passing, ewip_passed), per group: total, eu, unit, to, abnormal, ewip,
-- normal_display, split {to, abnormal, ewip}: [cents per component]; and the totals. Refuses negative units,
-- unbalanced units and (defensively) EU = 0 with a cost: the engine turns that case into a D4 variance first.
CREATE FUNCTION wardah_internal.mfg_sc_stage_wa_209(p jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = ''
AS $fn$
DECLARE
  u jsonb := p->'units';
  v_bwip numeric := (u->>'bwip')::numeric;
  v_rec numeric := (u->>'received')::numeric;
  v_comp numeric := (u->>'completed')::numeric;
  v_ewip numeric := (u->>'ewip')::numeric;
  v_spoil numeric := (u->>'spoiled')::numeric;
  v_insp numeric := (p->>'inspection_pct')::numeric;
  v_conv_e numeric := (p->>'conv_ewip_pct')::numeric;
  v_rate numeric := (p->>'normal_rate_pct')::numeric * 0.01;
  v_ewip_passed numeric;
  v_passing numeric;
  v_normal numeric;
  v_abn numeric;
  v_p numeric;
  v_g jsonb;
  v_cents numeric[];
  v_c numeric;
  v_e numeric;
  v_sp numeric;
  v_eu numeric;
  v_d numeric;
  v_nums numeric[];
  v_tot numeric[];
  v_cells jsonb;
  v_ndisp numeric;
  v_groups jsonb := '[]'::jsonb;
  v_to numeric := 0;
  v_ab numeric := 0;
  v_ew numeric := 0;
  v_acc numeric := 0;
BEGIN
  IF v_bwip IS NULL OR v_rec IS NULL OR v_comp IS NULL OR v_ewip IS NULL OR v_spoil IS NULL
     OR v_bwip < 0 OR v_rec < 0 OR v_comp < 0 OR v_ewip < 0 OR v_spoil < 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_UNITS_INVALID';
  END IF;
  IF v_bwip + v_rec <> v_comp + v_ewip + v_spoil THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_UNITS_UNBALANCED';
  END IF;
  v_ewip_passed := CASE WHEN v_ewip > 0 AND v_conv_e >= v_insp THEN v_ewip ELSE 0 END;
  v_passing := v_comp + v_ewip_passed;
  v_normal := LEAST(v_spoil, v_rate * v_passing);
  v_abn := v_spoil - v_normal;
  v_p := CASE WHEN v_passing > 0 THEN v_passing ELSE 1 END;
  FOR v_g IN SELECT e FROM jsonb_array_elements(COALESCE(p->'groups', '[]'::jsonb)) e LOOP
    v_cents := ARRAY(SELECT (c->>'cents')::numeric FROM jsonb_array_elements(COALESCE(v_g->'components', '[]'::jsonb))
                     WITH ORDINALITY t(c, o) ORDER BY o);
    IF EXISTS (SELECT 1 FROM unnest(v_cents) x WHERE x IS NULL OR x < 0 OR x <> trunc(x)) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_NEGATIVE_COST: ' || (v_g->>'g');
    END IF;
    v_c := (SELECT COALESCE(sum(x), 0) FROM unnest(v_cents) x);
    v_e := (v_g->>'ewip_pct')::numeric * 0.01;
    v_sp := (v_g->>'spoil_pct')::numeric * 0.01;
    v_eu := v_comp + v_spoil * v_sp + v_ewip * v_e;
    IF v_eu = 0 THEN
      IF v_c > 0 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_EU_ZERO: ' || (v_g->>'g');
      END IF;
      v_nums := ARRAY[0, 0, 0]::numeric[];
      v_d := 1;
      v_ndisp := 0;
    ELSE
      v_d := v_eu * v_p;
      v_nums := ARRAY[
        v_c * (v_comp * v_p + CASE WHEN v_passing > 0 THEN v_normal * v_sp * v_comp ELSE 0 END),
        v_c * v_abn * v_sp * v_p,
        v_c * (v_ewip * v_e * v_p + CASE WHEN v_passing > 0 THEN v_normal * v_sp * v_ewip_passed ELSE 0 END)];
      v_ndisp := div(2 * v_normal * v_sp * v_c + v_eu, 2 * v_eu);
    END IF;
    v_tot := wardah_internal.mfg_sc_lr_209(v_c, v_nums, v_d);
    v_cells := wardah_internal.mfg_sc_matrix_209(v_tot, v_cents);
    v_groups := v_groups || jsonb_build_array(jsonb_build_object(
      'g', v_g->>'g',
      'components', COALESCE(v_g->'components', '[]'::jsonb),
      'total', v_c, 'eu', v_eu,
      'unit', CASE WHEN v_eu = 0 THEN 0 ELSE round(v_c / v_eu / 100, 6) END,
      'to', v_tot[1], 'abnormal', v_tot[2], 'ewip', v_tot[3], 'normal_display', v_ndisp,
      'split', jsonb_build_object('to', v_cells->0, 'abnormal', v_cells->1, 'ewip', v_cells->2)));
    v_to := v_to + v_tot[1];
    v_ab := v_ab + v_tot[2];
    v_ew := v_ew + v_tot[3];
    v_acc := v_acc + v_c;
  END LOOP;
  IF v_to + v_ab + v_ew <> v_acc THEN
    RAISE EXCEPTION USING ERRCODE = 'XX000', MESSAGE = 'STAGE_COST_ROUNDING_SUM';
  END IF;
  RETURN jsonb_build_object(
    'units', jsonb_build_object('bwip', v_bwip, 'received', v_rec, 'completed', v_comp, 'ewip', v_ewip, 'spoiled', v_spoil,
                                'normal', v_normal, 'abnormal', v_abn, 'passing', v_passing, 'ewip_passed', v_ewip_passed),
    'groups', v_groups, 'to', v_to, 'abnormal', v_ab, 'ewip', v_ew, 'accounted', v_acc);
END
$fn$;

-- Transfer lines from completed-output layers (reference_calculator.transfer_from_layers). Layers oldest first:
-- [{"calc", "units", "components": [{"key", "cents"}]}]; moves in movement order: [{"id", "units"}]. A line taking t of
-- the n units left in a layer takes round_half_up(left_c x t / n) of each component; the line that empties a layer takes
-- exactly what is left. Returns {"lines": [...], "left": [...]}; refuses an overdraw.
CREATE FUNCTION wardah_internal.mfg_sc_draw_209(p_layers jsonb, p_moves jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = ''
AS $fn$
DECLARE
  v_units numeric[];
  v_comps jsonb[];
  v_cents numeric[];
  v_take numeric[];
  v_mv jsonb;
  v_need numeric;
  v_t numeric;
  v_n numeric;
  v_lines jsonb := '[]'::jsonb;
  v_left jsonb := '[]'::jsonb;
  v_line_comps jsonb;
  v_total numeric;
  i integer;
  j integer;
  nl integer := jsonb_array_length(COALESCE(p_layers, '[]'::jsonb));
BEGIN
  FOR i IN 1..nl LOOP
    v_units[i] := (p_layers->(i - 1)->>'units')::numeric;
    v_comps[i] := COALESCE(p_layers->(i - 1)->'components', '[]'::jsonb);
  END LOOP;
  FOR v_mv IN SELECT e FROM jsonb_array_elements(COALESCE(p_moves, '[]'::jsonb)) e LOOP
    v_need := (v_mv->>'units')::numeric;
    FOR i IN 1..nl LOOP
      EXIT WHEN v_need = 0;
      CONTINUE WHEN v_units[i] = 0;
      v_t := LEAST(v_need, v_units[i]);
      v_n := v_units[i];
      v_cents := ARRAY(SELECT (c->>'cents')::numeric FROM jsonb_array_elements(v_comps[i]) WITH ORDINALITY t(c, o) ORDER BY o);
      v_take := '{}';
      FOR j IN 1..COALESCE(cardinality(v_cents), 0) LOOP
        v_take[j] := CASE WHEN v_t = v_n THEN v_cents[j] ELSE div(2 * v_cents[j] * v_t + v_n, 2 * v_n) END;
        IF v_take[j] < 0 OR v_take[j] > v_cents[j] THEN
          RAISE EXCEPTION USING ERRCODE = 'XX000', MESSAGE = 'STAGE_COST_ROUNDING_SUM';
        END IF;
      END LOOP;
      v_line_comps := '[]'::jsonb;
      v_total := 0;
      FOR j IN 1..COALESCE(cardinality(v_cents), 0) LOOP
        v_line_comps := v_line_comps || jsonb_build_array(jsonb_build_object('key', v_comps[i]->(j - 1)->'key', 'cents', v_take[j]));
        v_total := v_total + v_take[j];
        v_comps[i] := jsonb_set(v_comps[i], ARRAY[(j - 1)::text, 'cents'], to_jsonb(v_cents[j] - v_take[j]));
      END LOOP;
      v_units[i] := v_units[i] - v_t;
      v_need := v_need - v_t;
      v_lines := v_lines || jsonb_build_array(jsonb_build_object(
        'move', v_mv->'id', 'source', p_layers->(i - 1)->'calc', 'units', v_t, 'components', v_line_comps, 'total', v_total));
    END LOOP;
    IF v_need > 0 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_TRANSFER_EXCEEDS_COMPLETED';
    END IF;
  END LOOP;
  FOR i IN 1..nl LOOP
    v_left := v_left || jsonb_build_array(jsonb_build_object('calc', p_layers->(i - 1)->'calc', 'units', v_units[i],
                                                             'components', v_comps[i]));
  END LOOP;
  RETURN jsonb_build_object('lines', v_lines, 'left', v_left);
END
$fn$;

-- Component order (reference component_order / origin_rank): by origin stage sequence, then category
-- (transferred_in, material, conversion), then transferred_in, material, labor first and the rest by code (bytewise).
CREATE FUNCTION wardah_internal.mfg_sc_comp_rank_209(p_category text, p_component text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ''
AS $fn$
  SELECT CASE p_category WHEN 'transferred_in' THEN '0' WHEN 'material' THEN '1' ELSE '2' END
      || CASE p_component WHEN 'transferred_in' THEN '00' WHEN 'material' THEN '01' WHEN 'labor' THEN '02' ELSE '1:' || p_component END;
$fn$;

-- ---------------------------------------------------------------------------
-- 4. Engine helpers (invoker rights, no client EXECUTE).
-- ---------------------------------------------------------------------------

CREATE FUNCTION wardah_internal.mfg_sc_require_209(p_org uuid, p_key text)
RETURNS void LANGUAGE plpgsql STABLE SET search_path = ''
AS $fn$
BEGIN
  IF auth.uid() IS NULL OR NOT COALESCE(public.has_permission(auth.uid(), p_org, p_key::character varying), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'STAGE_COST_PERMISSION_DENIED: ' || p_key;
  END IF;
END
$fn$;

-- Explicit grant through an active, unexpired role that names the key; no Org Admin or Super Admin bypass (design §7.3,
-- the pattern of mfg_issue_require_explicit_207).
CREATE FUNCTION wardah_internal.mfg_sc_require_explicit_209(p_org uuid, p_key text)
RETURNS void LANGUAGE plpgsql STABLE SET search_path = ''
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
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'STAGE_COST_EXPLICIT_GRANT_REQUIRED: ' || p_key;
  END IF;
END
$fn$;

-- §8 lock order, shared by every 209 writer of an order: the 206 shared calendar lock, the 206 order advisory lock,
-- then the order row FOR UPDATE (the order of the 206/207/208 record approval). The stage WIP log is locked after it.
CREATE FUNCTION wardah_internal.mfg_sc_lock_mo_209(p_org uuid, p_mo uuid)
RETURNS void LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.manufacturing_orders WHERE id = p_mo AND org_id = p_org) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_MO_NOT_FOUND';
  END IF;
  PERFORM wardah_internal.mfg_production_lock_org_shared_206(p_org);
  PERFORM wardah_internal.mfg_production_lock_mo_206(p_mo);
  PERFORM 1 FROM public.manufacturing_orders WHERE id = p_mo AND org_id = p_org FOR UPDATE;
END
$fn$;

-- The calendar month P of an order stage: the calendar version in force, the month end, and the one stage WIP log
-- whose bounds are exactly the month (§2). Anything else is STAGE_COST_PERIOD_MISMATCH.
CREATE FUNCTION wardah_internal.mfg_sc_period_209(p_org uuid, p_mo uuid, p_stage uuid, p_period date, p_lock boolean)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
DECLARE
  v_tz text;
  v_end date;
  v_n integer;
  v_id uuid;
BEGIN
  IF p_period IS NULL OR extract(day FROM p_period) <> 1 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_PERIOD_MISMATCH: not a calendar month start';
  END IF;
  SELECT c.timezone INTO v_tz FROM wardah_internal.mfg_period_calendars_206 c
  WHERE c.org_id = p_org AND c.effective_from <= p_period ORDER BY c.effective_from DESC LIMIT 1;
  IF v_tz IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_PERIOD_CALENDAR_NOT_IN_FORCE';
  END IF;
  v_end := (p_period + interval '1 month' - interval '1 day')::date;
  SELECT count(*) INTO v_n FROM public.stage_wip_log w
  WHERE w.org_id = p_org AND w.mo_id = p_mo AND w.stage_id = p_stage
    AND w.period_start <= v_end AND w.period_end >= p_period;
  SELECT w.id INTO v_id FROM public.stage_wip_log w
  WHERE w.org_id = p_org AND w.mo_id = p_mo AND w.stage_id = p_stage
    AND w.period_start = p_period AND w.period_end = v_end;
  IF v_n <> 1 OR v_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_PERIOD_MISMATCH: ' || v_n || ' stage WIP log(s) for the month';
  END IF;
  IF p_lock THEN
    PERFORM 1 FROM public.stage_wip_log WHERE id = v_id FOR UPDATE;
  END IF;
  RETURN jsonb_build_object('period_start', p_period, 'period_end', v_end, 'timezone', v_tz, 'wip_log_id', v_id);
END
$fn$;

-- The current approved count of a key (R2): approved and not replaced by an approved count.
CREATE FUNCTION wardah_internal.mfg_sc_current_count_209(p_mo uuid, p_stage uuid, p_period date)
RETURNS wardah_internal.mfg_stage_period_counts_209 LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT c.* FROM wardah_internal.mfg_stage_period_counts_209 c
  WHERE c.mo_id = p_mo AND c.stage_id = p_stage AND c.period_start = p_period AND c.status = 'approved'
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_counts_209 n
                    WHERE n.replaces_count_id = c.id AND n.status = 'approved');
$fn$;

CREATE FUNCTION wardah_internal.mfg_sc_current_calc_209(p_mo uuid, p_stage uuid, p_period date)
RETURNS wardah_internal.mfg_stage_cost_calcs_209 LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT c.* FROM wardah_internal.mfg_stage_cost_calcs_209 c
  WHERE c.mo_id = p_mo AND c.stage_id = p_stage AND c.period_start = p_period AND c.state <> 'superseded';
$fn$;

-- The source rule of contract §10 for one source calculation, or NULL when it may be used.
CREATE FUNCTION wardah_internal.mfg_sc_source_state_209(p_calc wardah_internal.mfg_stage_cost_calcs_209)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ''
AS $fn$
  SELECT CASE WHEN p_calc.id IS NULL THEN 'STAGE_COST_SOURCE_MISSING'
              WHEN p_calc.state = 'superseded' THEN 'STAGE_COST_SOURCE_SUPERSEDED'
              WHEN p_calc.state = 'stale' THEN 'STAGE_COST_DEPENDENCY_STALE'
              WHEN p_calc.state NOT IN ('approved','posted') THEN 'STAGE_COST_SOURCE_NOT_APPROVED'
         END;
$fn$;

-- R1: the scrap rule in force at the period end for (order, stage): most specific level first, applied whole.
CREATE FUNCTION wardah_internal.mfg_sc_rule_209(p_org uuid, p_mo uuid, p_stage uuid, p_period_end date, p_tz text)
RETURNS wardah_internal.mfg_scrap_rules_209 LANGUAGE plpgsql STABLE SET search_path = ''
AS $fn$
DECLARE
  v_snap wardah_internal.mo_bom_snapshots_206;
  v_cat uuid;
  v_keys text[];
  v_level text;
  v_rule wardah_internal.mfg_scrap_rules_209;
  i integer;
BEGIN
  v_snap := wardah_internal.mo_bom_snapshot_at_206(p_mo,
              (((p_period_end + 1)::timestamp) AT TIME ZONE p_tz) - interval '1 microsecond');
  IF v_snap.id IS NOT NULL THEN
    SELECT it.category_id INTO v_cat FROM public.items it WHERE it.id = v_snap.bom_item_id;
  END IF;
  v_keys := ARRAY[
    CASE WHEN v_snap.id IS NULL THEN NULL ELSE 'bom_stage:' || v_snap.source_bom_id || '/' || p_stage END,
    CASE WHEN v_snap.id IS NULL THEN NULL ELSE 'bom_version:' || v_snap.source_bom_id END,
    CASE WHEN v_snap.id IS NULL THEN NULL ELSE 'item:' || v_snap.bom_item_id END,
    CASE WHEN v_cat IS NULL THEN NULL ELSE 'item_category:' || v_cat END,
    'company'];
  FOR i IN 1..5 LOOP
    v_level := (ARRAY['bom_stage','bom_version','item','item_category','company'])[i];
    CONTINUE WHEN v_keys[i] IS NULL;
    SELECT r.* INTO v_rule FROM wardah_internal.mfg_scrap_rules_209 r
    WHERE r.org_id = p_org AND r.level = v_level AND r.rule_key = v_keys[i] AND r.effective_from <= p_period_end
    ORDER BY r.effective_from DESC LIMIT 1;
    IF FOUND THEN
      RETURN v_rule;
    END IF;
  END LOOP;
  RETURN NULL;
END
$fn$;

-- C7 at the end of period P (§7.5), for every M207 key of the stage: expected and net cumulative up to P, and the
-- state. A movement of the stage without a WIP log has no period: STAGE_COST_ISSUE_PERIOD_UNKNOWN (gap 1).
CREATE FUNCTION wardah_internal.mfg_sc_issue_period_209(p_org uuid, p_mo uuid, p_stage uuid, p_period date)
RETURNS TABLE (key_id uuid, product_id uuid, product_code text, expected numeric, net numeric, state text)
LANGUAGE plpgsql STABLE SET search_path = ''
AS $fn$
BEGIN
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m
             WHERE m.mo_id = p_mo AND m.stage_id = p_stage AND m.stage_wip_log_id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_ISSUE_PERIOD_UNKNOWN',
      HINT = 'An issue of this stage has no stage WIP log, so its period is unknown; it is never assumed from posting_date.';
  END IF;
  RETURN QUERY
  WITH cr AS (
    SELECT c.record_id, c.snapshot_id, c.operation_sequence, c.stage_id, c.quantity, r.execution_period_start
    FROM wardah_internal.mfg_issue_current_records_207(p_mo) c
    JOIN wardah_internal.mfg_production_records_206 r ON r.id = c.record_id
    WHERE c.stage_id = p_stage
  ), ln AS (
    SELECT * FROM wardah_internal.mfg_issue_lines_207(p_mo) l WHERE l.stage_id = p_stage
  ), u AS (
    SELECT DISTINCT ln.product_id FROM cr JOIN ln
      ON ln.snapshot_id = cr.snapshot_id AND ln.operation_sequence = cr.operation_sequence
    WHERE ln.product_id IS NOT NULL
    UNION
    SELECT k.product_id FROM wardah_internal.mfg_issue_keys_207 k
    WHERE k.mo_id = p_mo AND k.stage_id = p_stage AND k.org_id = p_org
  ), v AS (
    SELECT u.product_id, k.id AS key_id,
      round(COALESCE((SELECT sum(cr.quantity * ln.qty_per_unit) FROM cr JOIN ln
                      ON ln.snapshot_id = cr.snapshot_id AND ln.operation_sequence = cr.operation_sequence
                      WHERE ln.product_id = u.product_id AND cr.execution_period_start <= p_period), 0), 6) AS expected,
      round(COALESCE((SELECT sum(CASE WHEN m.kind IN ('manual','backflush') THEN m.quantity ELSE -m.quantity END)
                      FROM wardah_internal.mfg_issue_movements_207 m
                      JOIN public.stage_wip_log w ON w.id = m.stage_wip_log_id
                      WHERE m.key_id = k.id AND w.period_start <= p_period), 0), 6) AS net
    FROM u LEFT JOIN wardah_internal.mfg_issue_keys_207 k
      ON k.mo_id = p_mo AND k.stage_id = p_stage AND k.product_id = u.product_id
  )
  SELECT v.key_id, v.product_id, pr.code::text, v.expected, v.net,
    CASE WHEN v.expected = v.net THEN 'none'
         WHEN EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_variance_classifications_207 x
                      WHERE x.key_id = v.key_id AND x.expected_qty = v.expected AND x.net_qty = v.net)
           OR EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_period_classifications_209 x
                      WHERE x.key_id = v.key_id AND x.period_start = p_period
                        AND x.expected_qty = v.expected AND x.net_qty = v.net) THEN 'classified'
         ELSE 'unclassified' END
  FROM v LEFT JOIN public.products pr ON pr.id = v.product_id
  ORDER BY pr.code, v.product_id;
END
$fn$;

-- Every input of one (order, stage, period), validated, frozen into one jsonb (design §3). Refuses only input defects
-- (§7.2). p_lock takes the row locks the calculation needs; reads pass false. Transfer lines are drawn here, excluding
-- the lines of this key and of stale receivers (they are redrawn when those are recalculated).
CREATE FUNCTION wardah_internal.mfg_sc_gather_209(p_org uuid, p_mo uuid, p_stage uuid, p_period date, p_lock boolean,
                                                  p_basis jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
DECLARE
  v_per jsonb;
  v_end date;
  v_tz text;
  v_wip public.stage_wip_log;
  v_pin wardah_internal.mo_cost_policy_pins;
  v_method text;
  v_count wardah_internal.mfg_stage_period_counts_209;
  v_first_approval timestamptz;
  v_records jsonb;
  v_comp numeric;
  v_spoil numeric;
  v_inputs jsonb;
  v_starts jsonb;
  v_transfers jsonb;
  v_received numeric;
  v_prev_log date;
  v_prev wardah_internal.mfg_stage_cost_calcs_209;
  v_beg jsonb;
  v_bwip numeric := 0;
  v_err text;
  v_mat_sum numeric;
  v_mat_ids jsonb;
  v_loads jsonb := '[]'::jsonb;
  v_wc record;
  v_c jsonb;
  v_lines jsonb := '[]'::jsonb;
  v_src record;
  v_layers jsonb;
  v_moves jsonb;
  v_draw jsonb;
  v_rule wardah_internal.mfg_scrap_rules_209;
  v_sf boolean;
  v_seq integer;
  v_stage_ok boolean;
  v_basis jsonb := '{}'::jsonb;
BEGIN
  v_per := wardah_internal.mfg_sc_period_209(p_org, p_mo, p_stage, p_period, p_lock);
  v_end := (v_per->>'period_end')::date;
  v_tz := v_per->>'timezone';
  SELECT * INTO v_wip FROM public.stage_wip_log WHERE id = (v_per->>'wip_log_id')::uuid;
  SELECT s.order_sequence INTO v_seq FROM public.manufacturing_stages s WHERE s.id = p_stage AND s.org_id = p_org;
  IF v_seq IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_STAGE_NOT_FOUND';
  END IF;

  -- Policy pin (contract §2): weighted average only.
  SELECT * INTO v_pin FROM wardah_internal.mo_cost_policy_pins WHERE mo_id = p_mo AND org_id = p_org;
  IF v_pin.mo_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'COST_POLICY_NOT_PINNED';
  END IF;
  SELECT v.stage_costing_method INTO v_method FROM wardah_internal.mfg_cost_policy_versions v WHERE v.id = v_pin.policy_version_id;
  IF v_method IS DISTINCT FROM 'weighted_average' THEN
    RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = 'STAGE_COST_FIFO_UNSUPPORTED';
  END IF;

  -- §2: an approved entry of this period that is late in a way only group E can place is refused, fail-closed:
  -- (a) recorded on a closed order; (b) its automatic issue charged another period's WIP log (gap 2 of §7.5);
  -- (c) approved after a calculation of this period was approved.
  SELECT min(c.approved_at) INTO v_first_approval FROM wardah_internal.mfg_stage_cost_calcs_209 c
  WHERE c.mo_id = p_mo AND c.stage_id = p_stage AND c.period_start = p_period AND c.approved_at IS NOT NULL;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_production_records_206 r
             WHERE r.mo_id = p_mo AND r.stage_id = p_stage AND r.execution_period_start = p_period AND r.status = 'approved'
               AND (r.after_close OR r.decided_at > v_first_approval
                    OR EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m
                               JOIN public.stage_wip_log w ON w.id = m.stage_wip_log_id
                               WHERE m.record_id = r.id AND m.kind = 'backflush' AND w.period_start <> p_period)))
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_production_inputs_206 i
                WHERE i.mo_id = p_mo AND i.stage_id = p_stage AND i.execution_period_start = p_period AND i.status = 'approved'
                  AND (i.after_close OR i.decided_at > v_first_approval)) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_LATE_PERIOD_UNDECIDED',
      HINT = 'An approved entry of this period is late (closed order, issue charged to another period, or approved after this period''s calculation was approved); its period is a group E decision.';
  END IF;

  -- R2: the count. Absence refuses, even when every other quantity is zero.
  v_count := wardah_internal.mfg_sc_current_count_209(p_mo, p_stage, p_period);
  IF v_count.id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_PERIOD_COUNT_MISSING';
  END IF;

  -- Completed and spoiled: current approved record versions of the period (206 + 207 corrections).
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', r.id, 'good', r.good_quantity, 'spoiled', r.spoiled_quantity) ORDER BY r.id), '[]'::jsonb),
         COALESCE(sum(r.good_quantity), 0), COALESCE(sum(r.spoiled_quantity), 0)
    INTO v_records, v_comp, v_spoil
  FROM wardah_internal.mfg_issue_current_records_207(p_mo) cr
  JOIN wardah_internal.mfg_production_records_206 r ON r.id = cr.record_id
  WHERE r.stage_id = p_stage AND r.execution_period_start = p_period;

  -- Received (R3): approved starts and transfers into this stage in the period. A start is valid only into the
  -- order's first stage (checked again here, not only at entry).
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', m.id, 'units', m.units) ORDER BY m.decided_at, m.id), '[]'::jsonb)
    INTO v_starts
  FROM wardah_internal.mfg_stage_moves_209 m
  WHERE m.mo_id = p_mo AND m.to_stage_id = p_stage AND m.period_start = p_period AND m.status = 'approved' AND m.kind = 'start';
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', m.id, 'units', m.units, 'from_stage', m.from_stage_id) ORDER BY m.decided_at, m.id), '[]'::jsonb)
    INTO v_transfers
  FROM wardah_internal.mfg_stage_moves_209 m
  WHERE m.mo_id = p_mo AND m.to_stage_id = p_stage AND m.period_start = p_period AND m.status = 'approved' AND m.kind = 'transfer';
  SELECT COALESCE(sum((e->>'units')::numeric), 0) INTO v_received
  FROM jsonb_array_elements(v_starts || v_transfers) e;

  -- Beginning WIP: the current calculation of the same stage in the previous WIP period, approved or posted.
  SELECT max(w.period_start) INTO v_prev_log FROM public.stage_wip_log w
  WHERE w.org_id = p_org AND w.mo_id = p_mo AND w.stage_id = p_stage AND w.period_start < p_period;
  IF v_prev_log IS NOT NULL THEN
    v_prev := wardah_internal.mfg_sc_current_calc_209(p_mo, p_stage, v_prev_log);
    v_err := wardah_internal.mfg_sc_source_state_209(v_prev);
    IF v_err IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = v_err || ': beginning WIP of ' || v_prev_log::text;
    END IF;
    IF v_prev.outputs_state <> 'computed' THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_SOURCE_NOT_APPROVED: beginning WIP of ' || v_prev_log::text;
    END IF;
    IF p_lock THEN
      PERFORM 1 FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_prev.id FOR UPDATE;
    END IF;
    v_bwip := (v_prev.outputs->'units'->>'ewip')::numeric;
    SELECT jsonb_build_object('calc_id', v_prev.id, 'version_no', v_prev.version_no, 'units', v_bwip,
             'groups', COALESCE(jsonb_object_agg(g->>'g', (
               SELECT COALESCE(jsonb_agg(jsonb_build_object('key', c->'key', 'cents', (g->'split'->'ewip'->>(o::integer - 1))::numeric) ORDER BY o), '[]'::jsonb)
               FROM jsonb_array_elements(g->'components') WITH ORDINALITY t(c, o))), '{}'::jsonb))
      INTO v_beg
    FROM jsonb_array_elements(COALESCE(v_prev.outputs->'groups', '[]'::jsonb)) g;
  END IF;

  -- Material (R6): Σ issue movements charged to (or credited against) this period's WIP log = its cost_material.
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m
             WHERE m.mo_id = p_mo AND m.stage_id = p_stage AND m.stage_wip_log_id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_ISSUE_PERIOD_UNKNOWN';
  END IF;
  SELECT COALESCE(sum(CASE WHEN m.kind IN ('manual','backflush') THEN m.value ELSE -m.value END), 0),
         COALESCE(jsonb_agg(m.id ORDER BY m.seq), '[]'::jsonb)
    INTO v_mat_sum, v_mat_ids
  FROM wardah_internal.mfg_issue_movements_207 m WHERE m.stage_wip_log_id = v_wip.id;
  IF round(v_mat_sum, 6) <> round(COALESCE(v_wip.cost_material, 0), 6) THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'STAGE_COST_MATERIAL_MISMATCH: movements ' || round(v_mat_sum, 6) || ' / WIP log ' || round(COALESCE(v_wip.cost_material, 0), 6);
  END IF;
  IF v_mat_sum < 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_NEGATIVE_COST: material';
  END IF;

  -- Conversion: one pinned-policy computation per work center with the approved hours of the period. Hours the
  -- 206 model cannot record (an absent activity; 206 refuses a zero quantity) are a measured zero.
  SELECT COALESCE(jsonb_agg(i.id ORDER BY i.id), '[]'::jsonb) INTO v_inputs
  FROM wardah_internal.mfg_production_inputs_206 i
  WHERE i.mo_id = p_mo AND i.stage_id = p_stage AND i.execution_period_start = p_period AND i.status = 'approved'
    AND i.input_kind IN ('labor_hours','machine_hours');
  FOR v_wc IN
    SELECT i.work_center_id,
           COALESCE(sum(i.quantity) FILTER (WHERE i.input_kind = 'labor_hours' AND i.activity = 'run'), 0) AS lr,
           COALESCE(sum(i.quantity) FILTER (WHERE i.input_kind = 'labor_hours' AND i.activity = 'setup'), 0) AS ls,
           COALESCE(sum(i.quantity) FILTER (WHERE i.input_kind = 'machine_hours' AND i.activity = 'run'), 0) AS mr,
           COALESCE(sum(i.quantity) FILTER (WHERE i.input_kind = 'machine_hours' AND i.activity = 'setup'), 0) AS ms
    FROM wardah_internal.mfg_production_inputs_206 i
    WHERE i.mo_id = p_mo AND i.stage_id = p_stage AND i.execution_period_start = p_period AND i.status = 'approved'
      AND i.input_kind IN ('labor_hours','machine_hours')
    GROUP BY i.work_center_id ORDER BY i.work_center_id
  LOOP
    v_c := wardah_internal.mfg_cost_policy_compute_205(p_org, v_pin.policy_version_id, v_wc.work_center_id,
             jsonb_build_object('labor', jsonb_build_object('run', v_wc.lr, 'setup', v_wc.ls),
                                'machine', jsonb_build_object('run', v_wc.mr, 'setup', v_wc.ms)), NULL);
    v_loads := v_loads || jsonb_build_array(jsonb_build_object(
      'work_center_id', v_wc.work_center_id,
      'hours', jsonb_build_object('labor', jsonb_build_object('run', v_wc.lr, 'setup', v_wc.ls),
                                  'machine', jsonb_build_object('run', v_wc.mr, 'setup', v_wc.ms)),
      'labor', (v_c->'cents'->>'labor')::bigint, 'pools', v_c->'cents'->'pools'));
  END LOOP;

  -- Transferred in (contract §6, R3): draw each approved transfer from the source stage's completed-output layers,
  -- oldest period first, from approved or posted current calculations only.
  FOR v_src IN SELECT DISTINCT (e->>'from_stage')::uuid AS from_stage FROM jsonb_array_elements(v_transfers) e ORDER BY 1 LOOP
    SELECT (s.order_sequence < v_seq) INTO v_stage_ok FROM public.manufacturing_stages s WHERE s.id = v_src.from_stage;
    IF NOT COALESCE(v_stage_ok, false) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_TRANSFER_DIRECTION_INVALID';
    END IF;
    v_layers := '[]'::jsonb;
    DECLARE
      v_log record;
      v_sc wardah_internal.mfg_stage_cost_calcs_209;
      v_used numeric;
      v_comps jsonb;
      v_taken uuid[];
    BEGIN
      FOR v_log IN SELECT w.period_start FROM public.stage_wip_log w
                   WHERE w.org_id = p_org AND w.mo_id = p_mo AND w.stage_id = v_src.from_stage AND w.period_start <= p_period
                   ORDER BY w.period_start LOOP
        v_sc := wardah_internal.mfg_sc_current_calc_209(p_mo, v_src.from_stage, v_log.period_start);
        IF v_sc.id IS NULL THEN
          RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_TRANSFER_UNCOSTED: ' || v_log.period_start::text;
        END IF;
        v_err := wardah_internal.mfg_sc_source_state_209(v_sc);
        IF v_err IS NOT NULL THEN
          RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = v_err || ': transfer source ' || v_log.period_start::text;
        END IF;
        IF p_lock THEN
          PERFORM 1 FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_sc.id FOR UPDATE;
        END IF;
        -- The other receivers whose lines this draw comes after (its basis). A new calculation (p_basis NULL) draws
        -- after every live receiver of this layer (current, not stale, not this key). Validating a saved calculation
        -- (p_basis = its stored basis) replays its draw after exactly the receivers it drew after, so a receiver that
        -- drew later never changes an earlier receiver's rounding (review of #342, Codex P2).
        IF p_basis IS NULL THEN
          SELECT COALESCE(array_agg(DISTINCT rc.id ORDER BY rc.id), '{}') INTO v_taken
          FROM wardah_internal.mfg_stage_transfer_lines_209 l
          JOIN wardah_internal.mfg_stage_cost_calcs_209 rc ON rc.id = l.receiving_calc_id
          WHERE l.source_calc_id = v_sc.id AND rc.state IN ('calculated','approved','posted')
            AND NOT (rc.stage_id = p_stage AND rc.period_start = p_period);
        ELSE
          SELECT COALESCE(array_agg(x::uuid ORDER BY x::uuid), '{}') INTO v_taken
          FROM jsonb_array_elements_text(COALESCE(p_basis->(v_sc.id::text), '[]'::jsonb)) x;
        END IF;
        v_basis := v_basis || jsonb_build_object(v_sc.id::text, to_jsonb(v_taken));
        SELECT COALESCE(sum(l.units), 0) INTO v_used
        FROM wardah_internal.mfg_stage_transfer_lines_209 l
        WHERE l.source_calc_id = v_sc.id AND l.receiving_calc_id = ANY (v_taken);
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                 'key', jsonb_build_object('o', y.origin_stage_id, 's', y.origin_seq, 'g', y.category, 'c', y.component),
                 'cents', y.amount_cents - COALESCE((
                   SELECT sum((lc->>'cents')::bigint)
                   FROM wardah_internal.mfg_stage_transfer_lines_209 l
                   CROSS JOIN LATERAL jsonb_array_elements(l.components) lc
                   WHERE l.source_calc_id = v_sc.id AND l.receiving_calc_id = ANY (v_taken)
                     AND (lc->'key'->>'o')::uuid = y.origin_stage_id AND lc->'key'->>'g' = y.category
                     AND lc->'key'->>'c' = y.component), 0))
                 ORDER BY y.origin_seq, wardah_internal.mfg_sc_comp_rank_209(y.category, y.component) COLLATE "C"), '[]'::jsonb)
          INTO v_comps
        FROM wardah_internal.mfg_stage_cost_layers_209 y WHERE y.calc_id = v_sc.id;
        v_layers := v_layers || jsonb_build_array(jsonb_build_object('calc', v_sc.id, 'units', v_sc.units_completed - v_used,
                                                                     'components', v_comps));
      END LOOP;
    END;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('id', e->'id', 'units', e->'units') ORDER BY o), '[]'::jsonb) INTO v_moves
    FROM jsonb_array_elements(v_transfers) WITH ORDINALITY t(e, o) WHERE (e->>'from_stage')::uuid = v_src.from_stage;
    v_draw := wardah_internal.mfg_sc_draw_209(v_layers, v_moves);
    v_lines := v_lines || (v_draw->'lines');
  END LOOP;

  -- Units (design §3): four independent sources; the balance is a check, not a derivation.
  IF v_count.units < 0 OR v_comp < 0 OR v_spoil < 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_UNITS_INVALID';
  END IF;
  IF v_bwip + v_received <> v_comp + v_count.units + v_spoil THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = format('STAGE_COST_UNITS_UNBALANCED: beginning %s + received %s <> completed %s + ending WIP %s + spoiled %s',
                       v_bwip, v_received, v_comp, v_count.units, v_spoil);
  END IF;

  v_rule := wardah_internal.mfg_sc_rule_209(p_org, p_mo, p_stage, v_end, v_tz);
  -- D1: a snapshot line of this stage with scrap_factor > 0 (any approved snapshot of the order).
  SELECT EXISTS (
    SELECT 1 FROM wardah_internal.mo_bom_snapshot_lines_206 l
    JOIN wardah_internal.mo_bom_snapshots_206 s ON s.id = l.snapshot_id AND s.mo_id = p_mo AND s.status = 'approved'
    JOIN wardah_internal.mo_bom_snapshot_operations_206 o ON o.snapshot_id = l.snapshot_id
     AND (o.operation_sequence = l.operation_sequence
          OR (l.operation_sequence IS NULL AND o.operation_sequence =
              (SELECT min(o2.operation_sequence) FROM wardah_internal.mo_bom_snapshot_operations_206 o2 WHERE o2.snapshot_id = l.snapshot_id)))
    WHERE o.stage_id = p_stage AND l.scrap_factor_percent > 0) INTO v_sf;

  RETURN jsonb_build_object(
    'logic', '209.1',
    'org_id', p_org, 'mo_id', p_mo, 'stage_id', p_stage, 'stage_seq', v_seq,
    'period_start', p_period, 'period_end', v_end, 'timezone', v_tz, 'wip_log_id', v_wip.id,
    'policy_version_id', v_pin.policy_version_id,
    'count', jsonb_build_object('id', v_count.id, 'units', v_count.units, 'material_pct', v_count.material_pct,
                                'conversion_pct', v_count.conversion_pct, 'counted_on', v_count.counted_on),
    'records', v_records, 'inputs', v_inputs, 'starts', v_starts, 'transfers', v_transfers,
    'units', jsonb_build_object('bwip', v_bwip, 'received', v_received, 'completed', v_comp, 'ewip', v_count.units,
                                'spoiled', v_spoil),
    'beginning', v_beg,
    'material', jsonb_build_object('movement_ids', v_mat_ids, 'value', round(v_mat_sum, 6),
                                   'cents', round(v_mat_sum * 100)),
    'loads', v_loads,
    'transfer_lines', v_lines,
    'transfer_basis', v_basis,
    'rule', CASE WHEN v_rule.id IS NULL THEN NULL ELSE jsonb_build_object(
              'id', v_rule.id, 'version_no', v_rule.version_no, 'level', v_rule.level, 'rate_pct', v_rule.rate_pct,
              'inspection_pct', v_rule.inspection_pct, 'effective_from', v_rule.effective_from) END,
    'scrap_factor_lines', v_sf);
END
$fn$;

-- The computation (design §5-§6) from frozen inputs. Never refuses on D3, D4 or C7 (those are approval gates); refuses
-- a negative category cost. Returns {state, units, groups, to, abnormal, ewip, accounted, variances, warnings, layer}.
CREATE FUNCTION wardah_internal.mfg_sc_compute_209(p_in jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = ''
AS $fn$
DECLARE
  v_stage jsonb := jsonb_build_object('o', p_in->>'stage_id', 's', (p_in->>'stage_seq')::integer);
  u jsonb := p_in->'units';
  v_comp numeric := (u->>'completed')::numeric;
  v_ewip numeric := (u->>'ewip')::numeric;
  v_spoil numeric := (u->>'spoiled')::numeric;
  v_rule jsonb := NULLIF(p_in->'rule', 'null'::jsonb);
  v_insp numeric;
  v_rate numeric;
  v_warn jsonb := '[]'::jsonb;
  v_groups jsonb := '[]'::jsonb;
  v_spec jsonb;
  v_comps jsonb;
  v_c numeric;
  v_g text;
  v_e numeric;
  v_sp numeric;
  v_eu numeric;
  v_var jsonb := '[]'::jsonb;
  v_res jsonb;
  v_totals jsonb := '{}'::jsonb;
  v_layer jsonb := '[]'::jsonb;
  v_any boolean := false;
  r record;
BEGIN
  IF v_rule IS NOT NULL AND COALESCE((p_in->>'scrap_factor_lines')::boolean, false) THEN
    v_warn := jsonb_build_array('STAGE_COST_LOSS_BOUNDARY_REVIEW');       -- D1, non-blocking
  END IF;
  -- Components of each category, in component order.
  FOREACH v_g IN ARRAY ARRAY['transferred_in','material','conversion'] LOOP
    WITH raw AS (
      SELECT (c->'key') AS key, (c->>'cents')::numeric AS cents
      FROM jsonb_array_elements(COALESCE(p_in->'beginning'->'groups'->v_g, '[]'::jsonb)) c
      UNION ALL
      SELECT lc->'key', (lc->>'cents')::numeric
      FROM jsonb_array_elements(CASE WHEN v_g = 'transferred_in' THEN COALESCE(p_in->'transfer_lines', '[]'::jsonb) ELSE '[]'::jsonb END) l
      CROSS JOIN LATERAL jsonb_array_elements(l->'components') lc
      UNION ALL
      SELECT v_stage || jsonb_build_object('g', 'material', 'c', 'material'), (p_in->'material'->>'cents')::numeric
      WHERE v_g = 'material' AND (p_in->'material'->>'cents')::numeric <> 0
      UNION ALL
      SELECT v_stage || jsonb_build_object('g', 'conversion', 'c', 'labor'), (ld->>'labor')::numeric
      FROM jsonb_array_elements(COALESCE(p_in->'loads', '[]'::jsonb)) ld WHERE v_g = 'conversion'
      UNION ALL
      SELECT v_stage || jsonb_build_object('g', 'conversion', 'c', pl.key), pl.value::text::numeric
      FROM jsonb_array_elements(COALESCE(p_in->'loads', '[]'::jsonb)) ld CROSS JOIN LATERAL jsonb_each(ld->'pools') pl
      WHERE v_g = 'conversion'
    ), agg AS (
      SELECT key, sum(cents) AS cents FROM raw GROUP BY key
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object('key', key, 'cents', cents)
                              ORDER BY (key->>'s')::integer, wardah_internal.mfg_sc_comp_rank_209(key->>'g', key->>'c') COLLATE "C"), '[]'::jsonb),
           COALESCE(sum(cents), 0)
      INTO v_comps, v_c FROM agg;
    IF v_c < 0 OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_comps) c WHERE (c->>'cents')::numeric < 0) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_NEGATIVE_COST: ' || v_g;
    END IF;
    IF jsonb_array_length(v_comps) = 0 THEN
      CONTINUE;
    END IF;
    v_e := CASE v_g WHEN 'transferred_in' THEN 100 WHEN 'material' THEN (p_in->'count'->>'material_pct')::numeric
                    ELSE (p_in->'count'->>'conversion_pct')::numeric END;
    v_groups := v_groups || jsonb_build_array(jsonb_build_object('g', v_g, 'ewip_pct', v_e, 'components', v_comps, 'total', v_c));
  END LOOP;

  -- D3: spoiled units and no rule at any level -> inputs, totals and the EU that do not depend on the rule are kept;
  -- the good/normal/abnormal split is not computed (absence is not 0%).
  IF v_spoil > 0 AND v_rule IS NULL THEN
    RETURN jsonb_build_object('state', 'pending_scrap_rule', 'units', u,
      'groups', (SELECT COALESCE(jsonb_agg(g || jsonb_build_object('eu',
                   CASE WHEN g->>'g' = 'conversion' THEN NULL
                        ELSE v_comp + v_spoil + v_ewip * (g->>'ewip_pct')::numeric * 0.01 END)), '[]'::jsonb)
                 FROM jsonb_array_elements(v_groups) g),
      'accounted', (SELECT COALESCE(sum((g->>'total')::numeric), 0) FROM jsonb_array_elements(v_groups) g),
      'variances', '[]'::jsonb, 'warnings', v_warn, 'layer', '[]'::jsonb);
  END IF;
  v_insp := COALESCE((v_rule->>'inspection_pct')::numeric, 100);
  v_rate := COALESCE((v_rule->>'rate_pct')::numeric, 0);

  -- D4: per category, EU = 0 and cost > 0 -> a pending period variance; the category keeps no cost.
  v_spec := '[]'::jsonb;
  FOR r IN SELECT g FROM jsonb_array_elements(v_groups) g LOOP
    v_sp := CASE WHEN r.g->>'g' = 'conversion' THEN v_insp ELSE 100 END;
    v_eu := v_comp + v_spoil * v_sp * 0.01 + v_ewip * (r.g->>'ewip_pct')::numeric * 0.01;
    IF v_eu = 0 THEN
      IF (r.g->>'total')::numeric > 0 THEN
        v_var := v_var || jsonb_build_array(jsonb_build_object('category', r.g->>'g', 'amount_cents', (r.g->>'total')::numeric,
                                                               'components', r.g->'components'));
      END IF;
      v_spec := v_spec || jsonb_build_array(jsonb_build_object('g', r.g->>'g', 'ewip_pct', r.g->'ewip_pct', 'spoil_pct', v_sp,
                                                               'components', '[]'::jsonb));
    ELSE
      v_spec := v_spec || jsonb_build_array(jsonb_build_object('g', r.g->>'g', 'ewip_pct', r.g->'ewip_pct', 'spoil_pct', v_sp,
                                                               'components', r.g->'components'));
      IF (r.g->>'total')::numeric <> 0 THEN v_any := true; END IF;
    END IF;
  END LOOP;

  v_res := wardah_internal.mfg_sc_stage_wa_209(jsonb_build_object(
    'units', u, 'normal_rate_pct', v_rate, 'inspection_pct', v_insp,
    'conv_ewip_pct', (p_in->'count'->>'conversion_pct')::numeric, 'groups', v_spec));
  IF NOT v_any THEN   -- reference_208.calculate_draft: no cost left -> no spoilage split
    v_res := jsonb_set(jsonb_set(v_res, '{units,normal}', '0'::jsonb), '{units,abnormal}', '0'::jsonb);
  END IF;
  -- The completed-output layer: own categories keyed (this stage, category, component); transferred-in keeps its key.
  SELECT COALESCE(jsonb_agg(jsonb_build_object('key', c->'key', 'cents', (g->'split'->'to'->>(o::integer - 1))::numeric)
                            ORDER BY (c->'key'->>'s')::integer, wardah_internal.mfg_sc_comp_rank_209(c->'key'->>'g', c->'key'->>'c') COLLATE "C"), '[]'::jsonb)
    INTO v_layer
  FROM jsonb_array_elements(v_res->'groups') g CROSS JOIN LATERAL jsonb_array_elements(g->'components') WITH ORDINALITY t(c, o);
  IF (SELECT COALESCE(sum((x->>'cents')::numeric), 0) FROM jsonb_array_elements(v_layer) x) <> (v_res->>'to')::numeric THEN
    RAISE EXCEPTION USING ERRCODE = 'XX000', MESSAGE = 'STAGE_COST_LAYER_SUM';
  END IF;
  RETURN v_res || jsonb_build_object('state', 'computed', 'variances', v_var, 'warnings', v_warn, 'layer', v_layer,
    'accounted_with_variances', (v_res->>'accounted')::numeric
                                + (SELECT COALESCE(sum((x->>'amount_cents')::numeric), 0) FROM jsonb_array_elements(v_var) x));
END
$fn$;

-- Dependants of a calculation version, direct and indirect (contract §10), among current versions.
CREATE FUNCTION wardah_internal.mfg_sc_dependants_209(p_calc uuid)
RETURNS TABLE (calc_id uuid) LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  WITH RECURSIVE d(id) AS (
    SELECT s.calc_id FROM wardah_internal.mfg_stage_cost_calc_sources_209 s
    JOIN wardah_internal.mfg_stage_cost_calcs_209 c ON c.id = s.calc_id
    WHERE s.source_calc_id = p_calc AND c.state <> 'superseded'
    UNION
    SELECT s.calc_id FROM wardah_internal.mfg_stage_cost_calc_sources_209 s
    JOIN d ON s.source_calc_id = d.id
    JOIN wardah_internal.mfg_stage_cost_calcs_209 c ON c.id = s.calc_id
    WHERE c.state <> 'superseded'
  )
  SELECT id FROM d;
$fn$;

-- Every calculation a calculation was built on, directly or through its sources (beginning WIP and transfer layers),
-- nearest first. Used by the approval gate: a source whose own inputs changed since it was approved must be
-- recalculated before anything built on it is approved.
CREATE FUNCTION wardah_internal.mfg_sc_ancestors_209(p_calc uuid)
RETURNS TABLE (calc_id uuid, depth integer) LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  WITH RECURSIVE a(id, depth) AS (
    SELECT s.source_calc_id, 1 FROM wardah_internal.mfg_stage_cost_calc_sources_209 s WHERE s.calc_id = p_calc
    UNION
    SELECT s.source_calc_id, a.depth + 1 FROM wardah_internal.mfg_stage_cost_calc_sources_209 s JOIN a ON s.calc_id = a.id
  )
  SELECT a.id, min(a.depth)::integer FROM a GROUP BY a.id;
$fn$;

-- The approval gates of a calculation, live, in the fixed order of §7.4 (empty = it may be approved).
CREATE FUNCTION wardah_internal.mfg_sc_gates_209(p_calc uuid, p_lock boolean)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
DECLARE
  v_c wardah_internal.mfg_stage_cost_calcs_209;
  v_anc wardah_internal.mfg_stage_cost_calcs_209;
  v_out text[] := '{}';
  v_src record;
  v_err text;
  v_now jsonb;
  v_list text;
  v_mapped boolean;
BEGIN
  SELECT * INTO v_c FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = p_calc;
  -- 1. dependency and sources (contract §10), then the inputs themselves (a changed input makes the draft stale).
  IF v_c.state = 'stale' THEN
    v_out := v_out || 'STAGE_COST_DEPENDENCY_STALE'::text;
  ELSE
    FOR v_src IN SELECT s.* FROM wardah_internal.mfg_stage_cost_calc_sources_209 s WHERE s.calc_id = p_calc LOOP
      v_err := wardah_internal.mfg_sc_source_state_209(
                 (SELECT x FROM wardah_internal.mfg_stage_cost_calcs_209 x WHERE x.id = v_src.source_calc_id));
      IF v_err IS NOT NULL AND NOT (v_err = ANY(v_out)) THEN
        v_out := v_out || v_err;
      END IF;
    END LOOP;
    IF cardinality(v_out) = 0 THEN
      BEGIN
        v_now := wardah_internal.mfg_sc_gather_209(v_c.org_id, v_c.mo_id, v_c.stage_id, v_c.period_start, p_lock,
                                                   COALESCE(v_c.inputs->'transfer_basis', '{}'::jsonb));
        IF md5(v_now::text) IS DISTINCT FROM v_c.fingerprint THEN
          v_out := v_out || 'STAGE_COST_DEPENDENCY_STALE'::text;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE 'STAGE\_COST\_%' AND SQLERRM NOT LIKE 'COST\_POLICY\_%' AND SQLERRM NOT LIKE 'MFG\_%' THEN
          RAISE;
        END IF;
        v_out := v_out || split_part(SQLERRM, ':', 1);
      END;
    END IF;
    -- Every source, direct or indirect, must still match its own inputs: a source approved on inputs that later
    -- changed (a replacement count, a corrected record) is not recalculated by anything, and its stored outputs would
    -- otherwise flow into this calculation. Its state was already checked above; here its inputs are gathered live.
    -- A source whose period now refuses a calculation (a late entry of group E) refuses this approval too.
    IF cardinality(v_out) = 0 THEN
      FOR v_anc IN SELECT x.* FROM wardah_internal.mfg_sc_ancestors_209(p_calc) a
                   JOIN wardah_internal.mfg_stage_cost_calcs_209 x ON x.id = a.calc_id
                   ORDER BY a.depth, x.period_start, x.id LOOP
        v_err := wardah_internal.mfg_sc_source_state_209(v_anc);
        IF v_err IS NULL THEN
          BEGIN
            v_now := wardah_internal.mfg_sc_gather_209(v_anc.org_id, v_anc.mo_id, v_anc.stage_id, v_anc.period_start, p_lock,
                                                       COALESCE(v_anc.inputs->'transfer_basis', '{}'::jsonb));
            IF md5(v_now::text) IS DISTINCT FROM v_anc.fingerprint THEN
              v_err := 'STAGE_COST_SOURCE_INPUTS_CHANGED';
            END IF;
          EXCEPTION WHEN OTHERS THEN
            IF SQLERRM NOT LIKE 'STAGE\_COST\_%' AND SQLERRM NOT LIKE 'COST\_POLICY\_%' AND SQLERRM NOT LIKE 'MFG\_%' THEN
              RAISE;
            END IF;
            v_err := split_part(SQLERRM, ':', 1);
          END;
        END IF;
        IF v_err IS NOT NULL THEN
          v_out := v_out || (v_err || ': source ' || v_anc.id::text || ' (period ' || v_anc.period_start::text || ')');
          EXIT;
        END IF;
      END LOOP;
    END IF;
  END IF;
  -- 2. D3
  IF v_c.outputs_state = 'pending_scrap_rule' THEN
    v_out := v_out || 'STAGE_COST_SCRAP_POLICY_UNSET'::text;
  END IF;
  -- 3. C7 at the end of the calculation period
  BEGIN
    SELECT string_agg(COALESCE(x.product_code, x.product_id::text), ', ' ORDER BY x.product_code) INTO v_list
    FROM wardah_internal.mfg_sc_issue_period_209(v_c.org_id, v_c.mo_id, v_c.stage_id, v_c.period_start) x
    WHERE x.state = 'unclassified';
    IF v_list IS NOT NULL THEN
      v_out := v_out || ('STAGE_COST_ISSUE_VARIANCE_UNCLASSIFIED: ' || v_list);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'STAGE\_COST\_%' THEN RAISE; END IF;
    IF NOT (SQLERRM = ANY(v_out)) THEN v_out := v_out || SQLERRM; END IF;
  END;
  -- 4-6. D4
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_variances_209 v WHERE v.calc_id = p_calc) THEN
    SELECT EXISTS (
      SELECT 1 FROM public.gl_event_mappings m
      WHERE m.org_id = v_c.org_id AND m.event_code = 'MFG_PERIOD_VARIANCE' AND m.work_center_code IS NULL AND m.is_active
        AND EXISTS (SELECT 1 FROM public.gl_accounts a WHERE a.org_id = m.org_id AND a.code = m.debit_account_code
                    AND a.is_active IS TRUE AND a.allow_posting IS NOT FALSE)
        AND EXISTS (SELECT 1 FROM public.gl_accounts a WHERE a.org_id = m.org_id AND a.code = m.credit_account_code
                    AND a.is_active IS TRUE AND a.allow_posting IS NOT FALSE)) INTO v_mapped;
    IF NOT v_mapped THEN
      v_out := v_out || 'STAGE_COST_VARIANCE_ACCOUNT_UNMAPPED'::text;
    END IF;
    SELECT string_agg(v.category, ', ' ORDER BY v.category) INTO v_list
    FROM wardah_internal.mfg_stage_period_variances_209 v
    WHERE v.calc_id = p_calc AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_variance_classifications_209 x
                                             WHERE x.variance_id = v.id);
    IF v_list IS NOT NULL THEN
      v_out := v_out || ('STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED: ' || v_list);
    END IF;
    SELECT string_agg(v.category, ', ' ORDER BY v.category) INTO v_list
    FROM wardah_internal.mfg_stage_period_variances_209 v
    WHERE v.calc_id = p_calc AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_variance_approvals_209 x
                                             WHERE x.variance_id = v.id AND x.amount_cents = v.amount_cents);
    IF v_list IS NOT NULL THEN
      v_out := v_out || ('STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED: ' || v_list);
    END IF;
  END IF;
  RETURN to_jsonb(v_out);
END
$fn$;

CREATE FUNCTION wardah_internal.mfg_sc_calc_json_209(p_calc uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT to_jsonb(c) - 'idempotency_key' - 'approve_idempotency_key' - 'inputs'
         || jsonb_build_object(
              'variances', COALESCE((
                SELECT jsonb_agg(jsonb_build_object(
                  'id', v.id, 'category', v.category, 'amount_cents', v.amount_cents, 'amount', (v.amount_cents / 100.0)::numeric(18,2),
                  'state', CASE WHEN a.id IS NOT NULL AND a.amount_cents = v.amount_cents THEN 'approved'
                                WHEN x.id IS NOT NULL THEN 'classified' ELSE 'pending' END,
                  'classification', CASE WHEN x.id IS NULL THEN NULL ELSE jsonb_build_object(
                     'reason_id', x.reason_id, 'reason_text', x.reason_text, 'classified_by', x.classified_by, 'classified_at', x.classified_at) END,
                  'approval', CASE WHEN a.id IS NULL THEN NULL ELSE jsonb_build_object(
                     'approved_by', a.approved_by, 'approved_at', a.approved_at, 'amount_cents', a.amount_cents) END)
                  ORDER BY v.category)
                FROM wardah_internal.mfg_stage_period_variances_209 v
                LEFT JOIN wardah_internal.mfg_stage_period_variance_classifications_209 x ON x.variance_id = v.id
                LEFT JOIN wardah_internal.mfg_stage_period_variance_approvals_209 a ON a.variance_id = v.id
                WHERE v.calc_id = c.id), '[]'::jsonb),
              'sources', COALESCE((SELECT jsonb_agg(jsonb_build_object('source_calc_id', s.source_calc_id, 'kind', s.kind)
                                                    ORDER BY s.kind, s.source_calc_id)
                                   FROM wardah_internal.mfg_stage_cost_calc_sources_209 s WHERE s.calc_id = c.id), '[]'::jsonb),
              'transfer_lines', COALESCE((SELECT jsonb_agg(to_jsonb(l) ORDER BY l.seq)
                                          FROM wardah_internal.mfg_stage_transfer_lines_209 l WHERE l.receiving_calc_id = c.id), '[]'::jsonb))
  FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.id = p_calc;
$fn$;

DO $close_internal$
DECLARE v_sig text;
BEGIN
  FOR v_sig IN
    SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'wardah_internal' AND p.proname LIKE '%\_209' ESCAPE '\'
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', v_sig);
  END LOOP;
END
$close_internal$;

-- ---------------------------------------------------------------------------
-- 5. Client RPCs (authenticated only). Every identity is auth.uid(); no RPC takes a user.
-- ---------------------------------------------------------------------------

-- §5.2 / R1: add a scrap rule version (append-only; manufacturing settings guard of M201).
CREATE FUNCTION public.rpc_set_scrap_rule_209(
  p_org_id uuid, p_level text, p_bom_id uuid, p_stage_id uuid, p_item_id uuid, p_category_id uuid,
  p_rate_pct numeric, p_inspection_pct numeric, p_effective_from date, p_reason text, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_prev wardah_internal.mfg_scrap_rules_209;
  v_key text;
  v_no integer;
  v_row wardah_internal.mfg_scrap_rules_209;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT COALESCE(wardah_internal.manufacturing_settings_can_update_201(p_org_id), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MANUFACTURING_SETTINGS_UPDATE_DENIED';
  END IF;
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  SELECT * INTO v_prev FROM wardah_internal.mfg_scrap_rules_209 WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF (v_prev.level, v_prev.bom_id, v_prev.stage_id, v_prev.item_id, v_prev.category_id, v_prev.rate_pct, v_prev.inspection_pct,
        v_prev.effective_from) IS DISTINCT FROM
       (p_level, p_bom_id, p_stage_id, p_item_id, p_category_id, p_rate_pct, p_inspection_pct, p_effective_from) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  IF p_level IS NULL OR p_level NOT IN ('bom_stage','bom_version','item','item_category','company')
     OR (p_level = 'bom_stage' AND (p_bom_id IS NULL OR p_stage_id IS NULL OR p_item_id IS NOT NULL OR p_category_id IS NOT NULL))
     OR (p_level = 'bom_version' AND (p_bom_id IS NULL OR p_stage_id IS NOT NULL OR p_item_id IS NOT NULL OR p_category_id IS NOT NULL))
     OR (p_level = 'item' AND (p_item_id IS NULL OR p_bom_id IS NOT NULL OR p_stage_id IS NOT NULL OR p_category_id IS NOT NULL))
     OR (p_level = 'item_category' AND (p_category_id IS NULL OR p_bom_id IS NOT NULL OR p_stage_id IS NOT NULL OR p_item_id IS NOT NULL))
     OR (p_level = 'company' AND (p_bom_id IS NOT NULL OR p_stage_id IS NOT NULL OR p_item_id IS NOT NULL OR p_category_id IS NOT NULL)) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_SCRAP_RULE_KEY_INVALID';
  END IF;
  IF (p_bom_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.bom_headers WHERE id = p_bom_id AND org_id = p_org_id))
     OR (p_stage_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.manufacturing_stages WHERE id = p_stage_id AND org_id = p_org_id))
     OR (p_item_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.items WHERE id = p_item_id AND org_id = p_org_id))
     OR (p_category_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.categories WHERE id = p_category_id AND org_id = p_org_id)) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_SCRAP_RULE_KEY_NOT_FOUND';
  END IF;
  IF p_rate_pct IS NULL OR p_rate_pct < 0 OR p_rate_pct > 100 OR p_rate_pct <> round(p_rate_pct, 6)
     OR p_inspection_pct IS NULL OR p_inspection_pct < 0 OR p_inspection_pct > 100 OR p_inspection_pct <> round(p_inspection_pct, 2) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_SCRAP_RULE_VALUE_INVALID';
  END IF;
  IF p_effective_from IS NULL OR length(btrim(COALESCE(p_reason, ''))) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_SCRAP_RULE_VALUE_INVALID';
  END IF;
  v_key := CASE p_level WHEN 'bom_stage' THEN 'bom_stage:' || p_bom_id || '/' || p_stage_id
                        WHEN 'bom_version' THEN 'bom_version:' || p_bom_id
                        WHEN 'item' THEN 'item:' || p_item_id
                        WHEN 'item_category' THEN 'item_category:' || p_category_id
                        ELSE 'company' END;
  PERFORM pg_advisory_xact_lock(hashtextextended('wardah.mfg_scrap_rule_209:' || p_org_id || ':' || v_key, 209));
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_scrap_rules_209 r
             WHERE r.org_id = p_org_id AND r.level = p_level AND r.rule_key = v_key AND r.effective_from = p_effective_from) THEN
    RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'STAGE_COST_SCRAP_RULE_OVERLAP';
  END IF;
  SELECT COALESCE(max(version_no), 0) + 1 INTO v_no FROM wardah_internal.mfg_scrap_rules_209
  WHERE org_id = p_org_id AND level = p_level AND rule_key = v_key;
  INSERT INTO wardah_internal.mfg_scrap_rules_209 (org_id, level, bom_id, stage_id, item_id, category_id, rule_key, rate_pct,
    inspection_pct, effective_from, version_no, reason, created_by, idempotency_key)
  VALUES (p_org_id, p_level, p_bom_id, p_stage_id, p_item_id, p_category_id, v_key, p_rate_pct, p_inspection_pct,
          p_effective_from, v_no, btrim(p_reason), auth.uid(), p_idempotency_key)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.scrap_rule.add', 'mfg_scrap_rule', v_row.id::text,
          to_jsonb(v_row) - 'idempotency_key', jsonb_build_object('source', 'rpc_set_scrap_rule_209', 'migration', 209, 'reason', p_reason));
  RETURN to_jsonb(v_row) - 'idempotency_key' || jsonb_build_object('replayed', false);
END
$fn$;

-- R2: record an end-of-period count (or a correction naming the count it replaces).
CREATE FUNCTION public.rpc_record_stage_period_count_209(
  p_org_id uuid, p_mo_id uuid, p_stage_id uuid, p_period_start date, p_units numeric, p_material_pct numeric,
  p_conversion_pct numeric, p_counted_on date, p_replaces_count_id uuid, p_note text, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_prev wardah_internal.mfg_stage_period_counts_209;
  v_cur wardah_internal.mfg_stage_period_counts_209;
  v_row wardah_internal.mfg_stage_period_counts_209;
  v_tz text;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_209(p_org_id, 'manufacturing.stage_counts.record');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, p_mo_id);
  SELECT * INTO v_prev FROM wardah_internal.mfg_stage_period_counts_209 WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF (v_prev.mo_id, v_prev.stage_id, v_prev.period_start, v_prev.units, v_prev.material_pct, v_prev.conversion_pct,
        v_prev.counted_on, v_prev.replaces_count_id) IS DISTINCT FROM
       (p_mo_id, p_stage_id, p_period_start, p_units, p_material_pct, p_conversion_pct, p_counted_on, p_replaces_count_id) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.manufacturing_stages WHERE id = p_stage_id AND org_id = p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_STAGE_NOT_FOUND';
  END IF;
  IF p_units IS NULL OR p_units < 0 OR p_material_pct IS NULL OR p_material_pct < 0 OR p_material_pct > 100
     OR p_conversion_pct IS NULL OR p_conversion_pct < 0 OR p_conversion_pct > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_UNITS_INVALID';
  END IF;
  PERFORM wardah_internal.mfg_sc_period_209(p_org_id, p_mo_id, p_stage_id, p_period_start, false);
  SELECT c.timezone INTO v_tz FROM wardah_internal.mfg_period_calendars_206 c
  WHERE c.org_id = p_org_id AND c.effective_from <= p_period_start ORDER BY c.effective_from DESC LIMIT 1;
  IF p_counted_on IS NULL OR p_counted_on < p_period_start OR p_counted_on > (now() AT TIME ZONE v_tz)::date THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_COUNT_DATE_INVALID';
  END IF;
  v_cur := wardah_internal.mfg_sc_current_count_209(p_mo_id, p_stage_id, p_period_start);
  IF p_replaces_count_id IS DISTINCT FROM v_cur.id THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_COUNT_REPLACES_MISMATCH: current ' || COALESCE(v_cur.id::text, 'none');
  END IF;
  INSERT INTO wardah_internal.mfg_stage_period_counts_209 (org_id, mo_id, stage_id, period_start, units, material_pct, conversion_pct,
    counted_on, replaces_count_id, note, recorded_by, idempotency_key)
  VALUES (p_org_id, p_mo_id, p_stage_id, p_period_start, p_units, p_material_pct, p_conversion_pct, p_counted_on,
          p_replaces_count_id, NULLIF(btrim(COALESCE(p_note, '')), ''), auth.uid(), p_idempotency_key)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.stage_count.record', 'mfg_stage_period_count', v_row.id::text,
          to_jsonb(v_row) - 'idempotency_key', jsonb_build_object('source', 'rpc_record_stage_period_count_209', 'migration', 209));
  RETURN to_jsonb(v_row) - 'idempotency_key' || jsonb_build_object('replayed', false);
END
$fn$;

-- R2 / B7 pattern: approve or reject a count; never by its recorder, even an Org Admin.
CREATE FUNCTION public.rpc_decide_stage_period_count_209(p_org_id uuid, p_count_id uuid, p_action text, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_row wardah_internal.mfg_stage_period_counts_209;
  v_cur wardah_internal.mfg_stage_period_counts_209;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_209(p_org_id, 'manufacturing.stage_counts.approve');
  IF p_action IS NULL OR p_action NOT IN ('approve','reject') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_ACTION_INVALID';
  END IF;
  SELECT * INTO v_row FROM wardah_internal.mfg_stage_period_counts_209 WHERE id = p_count_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_COUNT_NOT_FOUND';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, v_row.mo_id);
  SELECT * INTO v_row FROM wardah_internal.mfg_stage_period_counts_209 WHERE id = p_count_id FOR UPDATE;
  IF v_row.recorded_by = auth.uid() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'STAGE_COST_SELF_APPROVAL_DENIED';
  END IF;
  IF v_row.status <> 'recorded' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_STATUS_INVALID: ' || v_row.status;
  END IF;
  IF p_action = 'reject' AND length(btrim(COALESCE(p_reason, ''))) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_REASON_REQUIRED';
  END IF;
  IF p_action = 'approve' THEN
    v_cur := wardah_internal.mfg_sc_current_count_209(v_row.mo_id, v_row.stage_id, v_row.period_start);
    IF v_row.replaces_count_id IS DISTINCT FROM v_cur.id THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_COUNT_REPLACES_MISMATCH: current ' || COALESCE(v_cur.id::text, 'none');
    END IF;
  END IF;
  UPDATE wardah_internal.mfg_stage_period_counts_209
     SET status = CASE p_action WHEN 'approve' THEN 'approved' ELSE 'rejected' END,
         decided_by = auth.uid(), decided_at = now(), decision_reason = NULLIF(btrim(COALESCE(p_reason, '')), '')
   WHERE id = p_count_id RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.stage_count.' || p_action, 'mfg_stage_period_count', p_count_id::text,
          jsonb_build_object('status', v_row.status), jsonb_build_object('source', 'rpc_decide_stage_period_count_209', 'migration', 209,
          'reason', p_reason));
  RETURN to_jsonb(v_row) - 'idempotency_key';
END
$fn$;

-- R3: record a start (into the order's first stage) or a transfer (to a later stage).
CREATE FUNCTION public.rpc_record_stage_move_209(
  p_org_id uuid, p_mo_id uuid, p_kind text, p_from_stage_id uuid, p_to_stage_id uuid, p_period_start date,
  p_units numeric, p_moved_on date, p_note text, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_prev wardah_internal.mfg_stage_moves_209;
  v_row wardah_internal.mfg_stage_moves_209;
  v_first integer;
  v_to_seq integer;
  v_from_seq integer;
  v_end date;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_209(p_org_id, 'manufacturing.stage_moves.record');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, p_mo_id);
  SELECT * INTO v_prev FROM wardah_internal.mfg_stage_moves_209 WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF (v_prev.mo_id, v_prev.kind, v_prev.from_stage_id, v_prev.to_stage_id, v_prev.period_start, v_prev.units, v_prev.moved_on)
       IS DISTINCT FROM (p_mo_id, p_kind, p_from_stage_id, p_to_stage_id, p_period_start, p_units, p_moved_on) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('start','transfer') OR (p_kind = 'start') <> (p_from_stage_id IS NULL)
     OR p_to_stage_id IS NULL OR p_units IS NULL OR p_units <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_MOVE_INVALID';
  END IF;
  -- The stages of the order are those of its approved snapshots' operations.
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
  v_end := (p_period_start + interval '1 month' - interval '1 day')::date;
  IF p_moved_on IS NULL OR p_moved_on < p_period_start OR p_moved_on > v_end THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD';
  END IF;
  INSERT INTO wardah_internal.mfg_stage_moves_209 (org_id, mo_id, kind, from_stage_id, to_stage_id, period_start, units, moved_on,
    note, recorded_by, idempotency_key)
  VALUES (p_org_id, p_mo_id, p_kind, p_from_stage_id, p_to_stage_id, p_period_start, p_units, p_moved_on,
          NULLIF(btrim(COALESCE(p_note, '')), ''), auth.uid(), p_idempotency_key)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.stage_move.record', 'mfg_stage_move', v_row.id::text,
          to_jsonb(v_row) - 'idempotency_key', jsonb_build_object('source', 'rpc_record_stage_move_209', 'migration', 209));
  RETURN to_jsonb(v_row) - 'idempotency_key' || jsonb_build_object('replayed', false);
END
$fn$;

CREATE FUNCTION public.rpc_decide_stage_move_209(p_org_id uuid, p_move_id uuid, p_action text, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_row wardah_internal.mfg_stage_moves_209;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_209(p_org_id, 'manufacturing.stage_moves.approve');
  IF p_action IS NULL OR p_action NOT IN ('approve','reject') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_ACTION_INVALID';
  END IF;
  SELECT * INTO v_row FROM wardah_internal.mfg_stage_moves_209 WHERE id = p_move_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_MOVE_NOT_FOUND';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, v_row.mo_id);
  SELECT * INTO v_row FROM wardah_internal.mfg_stage_moves_209 WHERE id = p_move_id FOR UPDATE;
  IF v_row.recorded_by = auth.uid() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'STAGE_COST_SELF_APPROVAL_DENIED';
  END IF;
  IF v_row.status <> 'recorded' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_STATUS_INVALID: ' || v_row.status;
  END IF;
  IF p_action = 'reject' AND length(btrim(COALESCE(p_reason, ''))) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_REASON_REQUIRED';
  END IF;
  UPDATE wardah_internal.mfg_stage_moves_209
     SET status = CASE p_action WHEN 'approve' THEN 'approved' ELSE 'rejected' END,
         decided_by = auth.uid(), decided_at = now(), decision_reason = NULLIF(btrim(COALESCE(p_reason, '')), '')
   WHERE id = p_move_id RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.stage_move.' || p_action, 'mfg_stage_move', p_move_id::text,
          jsonb_build_object('status', v_row.status), jsonb_build_object('source', 'rpc_decide_stage_move_209', 'migration', 209,
          'reason', p_reason));
  RETURN to_jsonb(v_row) - 'idempotency_key';
END
$fn$;

-- §7.2: calculate and save a draft (a new version when the inputs changed; the current one when they did not).
CREATE FUNCTION public.rpc_calculate_stage_cost_209(
  p_org_id uuid, p_mo_id uuid, p_stage_id uuid, p_period_start date, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_req wardah_internal.mfg_stage_cost_calc_requests_209;
  v_cur wardah_internal.mfg_stage_cost_calcs_209;
  v_in jsonb;
  v_fp text;
  v_out jsonb;
  v_id uuid;
  v_dep uuid;
  v_line jsonb;
  v_seq integer := 0;
  v_gates jsonb;
  v_stale integer := 0;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_209(p_org_id, 'manufacturing.costing.calculate');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, p_mo_id);
  -- A key is bound to the version it first returned, whether that request created a version or found the inputs
  -- unchanged; its replay returns that version and never calculates again.
  SELECT * INTO v_req FROM wardah_internal.mfg_stage_cost_calc_requests_209 WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF (v_req.mo_id, v_req.stage_id, v_req.period_start) IS DISTINCT FROM (p_mo_id, p_stage_id, p_period_start) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN wardah_internal.mfg_sc_calc_json_209(v_req.calc_id)
           || jsonb_build_object('replayed', true, 'unchanged', NOT v_req.created_new);
  END IF;
  v_in := wardah_internal.mfg_sc_gather_209(p_org_id, p_mo_id, p_stage_id, p_period_start, true, NULL);
  v_fp := md5(v_in::text);
  v_cur := wardah_internal.mfg_sc_current_calc_209(p_mo_id, p_stage_id, p_period_start);
  IF v_cur.id IS NOT NULL THEN
    PERFORM 1 FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_cur.id FOR UPDATE;
    -- Unchanged also when the current version's own draw replays (its stored transfer basis): a receiver that drew
    -- from the same layer later must not change this version's rounding (review of #342, Codex P2).
    -- (A replay that refuses, e.g. an overdraw once the moves changed, only means the inputs changed.)
    IF v_cur.fingerprint <> v_fp AND v_cur.state IN ('calculated','approved','posted') THEN
      BEGIN
        IF md5(wardah_internal.mfg_sc_gather_209(p_org_id, p_mo_id, p_stage_id, p_period_start, true,
                 COALESCE(v_cur.inputs->'transfer_basis', '{}'::jsonb))::text) = v_cur.fingerprint THEN
          v_fp := v_cur.fingerprint;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE 'STAGE\_COST\_%' AND SQLERRM NOT LIKE 'COST\_POLICY\_%' AND SQLERRM NOT LIKE 'MFG\_%' THEN
          RAISE;
        END IF;
      END;
    END IF;
    IF v_cur.fingerprint = v_fp AND v_cur.state IN ('calculated','approved','posted') THEN
      INSERT INTO wardah_internal.mfg_stage_cost_calc_requests_209 (org_id, mo_id, stage_id, period_start, calc_id, created_new,
        requested_by, idempotency_key)
      VALUES (p_org_id, p_mo_id, p_stage_id, p_period_start, v_cur.id, false, auth.uid(), p_idempotency_key);
      RETURN wardah_internal.mfg_sc_calc_json_209(v_cur.id)
             || jsonb_build_object('replayed', false, 'unchanged', true, 'gates', wardah_internal.mfg_sc_gates_209(v_cur.id, true));
    END IF;
    -- Contract §10: every dependant, direct and indirect, is checked before any state changes.
    IF v_cur.state = 'posted' THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_ALREADY_POSTED';
    END IF;
    IF EXISTS (SELECT 1 FROM wardah_internal.mfg_sc_dependants_209(v_cur.id) d
               JOIN wardah_internal.mfg_stage_cost_calcs_209 c ON c.id = d.calc_id WHERE c.state = 'posted') THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_DOWNSTREAM_POSTED';
    END IF;
  END IF;
  v_out := wardah_internal.mfg_sc_compute_209(v_in);

  -- Supersede the previous version and make every dependant stale, then write the new version.
  IF v_cur.id IS NOT NULL THEN
    FOR v_dep IN SELECT d.calc_id FROM wardah_internal.mfg_sc_dependants_209(v_cur.id) d ORDER BY d.calc_id LOOP
      UPDATE wardah_internal.mfg_stage_cost_calcs_209
         SET state = 'stale', stale_at = now(), stale_reason = 'source ' || v_cur.id || ' recalculated'
       WHERE id = v_dep AND state IN ('calculated','approved');
      v_stale := v_stale + 1;
    END LOOP;
    UPDATE wardah_internal.mfg_stage_cost_calcs_209 SET state = 'superseded', superseded_at = now() WHERE id = v_cur.id;
  END IF;
  INSERT INTO wardah_internal.mfg_stage_cost_calcs_209 (org_id, mo_id, stage_id, period_start, period_end, stage_wip_log_id,
    version_no, outputs_state, logic_version, fingerprint, inputs, outputs, warnings, units_completed, scrap_rule_id,
    scrap_rule_version, count_id, policy_version_id, calculated_by, idempotency_key)
  VALUES (p_org_id, p_mo_id, p_stage_id, p_period_start, (v_in->>'period_end')::date, (v_in->>'wip_log_id')::uuid,
          COALESCE(v_cur.version_no, 0) + 1, v_out->>'state', v_in->>'logic', v_fp, v_in, v_out, v_out->'warnings',
          (v_in->'units'->>'completed')::numeric, (v_in->'rule'->>'id')::uuid, (v_in->'rule'->>'version_no')::integer,
          (v_in->'count'->>'id')::uuid, (v_in->>'policy_version_id')::uuid, auth.uid(), p_idempotency_key)
  RETURNING id INTO v_id;
  INSERT INTO wardah_internal.mfg_stage_cost_calc_requests_209 (org_id, mo_id, stage_id, period_start, calc_id, created_new,
    requested_by, idempotency_key)
  VALUES (p_org_id, p_mo_id, p_stage_id, p_period_start, v_id, true, auth.uid(), p_idempotency_key);
  IF v_cur.id IS NOT NULL THEN
    UPDATE wardah_internal.mfg_stage_cost_calcs_209 SET superseded_by = v_id WHERE id = v_cur.id AND superseded_by IS NULL
      AND state = 'superseded';
  END IF;
  IF v_in->'beginning' IS NOT NULL AND v_in->'beginning' <> 'null'::jsonb THEN
    INSERT INTO wardah_internal.mfg_stage_cost_calc_sources_209 (calc_id, source_calc_id, kind)
    VALUES (v_id, (v_in->'beginning'->>'calc_id')::uuid, 'beginning');
  END IF;
  INSERT INTO wardah_internal.mfg_stage_cost_calc_sources_209 (calc_id, source_calc_id, kind)
  SELECT DISTINCT v_id, (l->>'source')::uuid, 'transfer' FROM jsonb_array_elements(v_in->'transfer_lines') l;
  FOR v_line IN SELECT l FROM jsonb_array_elements(v_in->'transfer_lines') l LOOP
    v_seq := v_seq + 1;
    INSERT INTO wardah_internal.mfg_stage_transfer_lines_209 (org_id, mo_id, move_id, source_calc_id, receiving_calc_id, seq, units,
      components, total_cents)
    VALUES (p_org_id, p_mo_id, (v_line->>'move')::uuid, (v_line->>'source')::uuid, v_id, v_seq, (v_line->>'units')::numeric,
            v_line->'components', (v_line->>'total')::bigint);
  END LOOP;
  -- Loading lines (one per work center and component) and the output split.
  INSERT INTO wardah_internal.mfg_stage_cost_lines_209 (calc_id, line_kind, category, origin_stage_id, component, amount_cents,
    work_center_id, policy_version_id, hours)
  SELECT v_id, 'load', 'conversion', p_stage_id, x.component, x.cents, (ld->>'work_center_id')::uuid,
         (v_in->>'policy_version_id')::uuid, ld->'hours'
  FROM jsonb_array_elements(v_in->'loads') ld
  CROSS JOIN LATERAL (SELECT 'labor' AS component, (ld->>'labor')::bigint AS cents
                      UNION ALL SELECT p.key, p.value::text::bigint FROM jsonb_each(ld->'pools') p) x;
  INSERT INTO wardah_internal.mfg_stage_cost_lines_209 (calc_id, line_kind, category, output, origin_stage_id, component, amount_cents)
  SELECT v_id, 'output', g->>'g', o.output, (c->'key'->>'o')::uuid, c->'key'->>'c',
         (g->'split'->o.output->>(i::integer - 1))::bigint
  FROM jsonb_array_elements(COALESCE(v_out->'groups', '[]'::jsonb)) g
  CROSS JOIN LATERAL jsonb_array_elements(g->'components') WITH ORDINALITY t(c, i)
  CROSS JOIN (VALUES ('to'), ('abnormal'), ('ewip')) o(output)
  WHERE v_out->>'state' = 'computed';
  INSERT INTO wardah_internal.mfg_stage_cost_layers_209 (calc_id, origin_stage_id, origin_seq, category, component, amount_cents)
  SELECT v_id, (x->'key'->>'o')::uuid, (x->'key'->>'s')::integer, x->'key'->>'g', x->'key'->>'c', (x->>'cents')::bigint
  FROM jsonb_array_elements(COALESCE(v_out->'layer', '[]'::jsonb)) x;
  INSERT INTO wardah_internal.mfg_stage_period_variances_209 (org_id, calc_id, category, amount_cents, components)
  SELECT p_org_id, v_id, x->>'category', (x->>'amount_cents')::bigint, x->'components'
  FROM jsonb_array_elements(COALESCE(v_out->'variances', '[]'::jsonb)) x;
  v_gates := wardah_internal.mfg_sc_gates_209(v_id, true);
  -- The gates at save are recorded in the audit row; approval re-evaluates them live.
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.stage_cost.calculate', 'mfg_stage_cost_calc', v_id::text,
          jsonb_build_object('version_no', COALESCE(v_cur.version_no, 0) + 1, 'fingerprint', v_fp, 'outputs_state', v_out->>'state',
                             'to', v_out->'to', 'ewip', v_out->'ewip', 'abnormal', v_out->'abnormal', 'gates', v_gates),
          jsonb_build_object('source', 'rpc_calculate_stage_cost_209', 'migration', 209, 'superseded', v_cur.id,
                             'stale_dependants', v_stale,
                             'before', CASE WHEN v_cur.id IS NULL THEN NULL ELSE jsonb_build_object(
                               'to', v_cur.outputs->'to', 'ewip', v_cur.outputs->'ewip', 'abnormal', v_cur.outputs->'abnormal') END));
  RETURN wardah_internal.mfg_sc_calc_json_209(v_id) || jsonb_build_object('replayed', false, 'unchanged', false, 'gates', v_gates);
END
$fn$;

-- §7.4: approve a calculation. The approver is not the drafter (R4); every gate is evaluated live, in order.
CREATE FUNCTION public.rpc_approve_stage_cost_209(p_org_id uuid, p_calc_id uuid, p_idempotency_key uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_c wardah_internal.mfg_stage_cost_calcs_209;
  v_gates jsonb;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_209(p_org_id, 'manufacturing.costing.approve');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  SELECT * INTO v_c FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = p_calc_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_CALC_NOT_FOUND';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, v_c.mo_id);
  PERFORM wardah_internal.mfg_sc_period_209(p_org_id, v_c.mo_id, v_c.stage_id, v_c.period_start, true);
  SELECT * INTO v_c FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = p_calc_id FOR UPDATE;
  IF v_c.approve_idempotency_key = p_idempotency_key THEN
    RETURN wardah_internal.mfg_sc_calc_json_209(v_c.id) || jsonb_build_object('replayed', true);
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE org_id = p_org_id
             AND approve_idempotency_key = p_idempotency_key) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_CONFLICT';
  END IF;
  IF v_c.calculated_by = auth.uid() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'STAGE_COST_SELF_APPROVAL_DENIED';
  END IF;
  IF v_c.state NOT IN ('calculated','stale') THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_STATE_INVALID: ' || v_c.state;
  END IF;
  v_gates := wardah_internal.mfg_sc_gates_209(v_c.id, true);
  IF jsonb_array_length(v_gates) > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = (SELECT string_agg(x, ' | ' ORDER BY o) FROM jsonb_array_elements_text(v_gates) WITH ORDINALITY t(x, o)),
      HINT = 'Approval gates of docs/db/STAGE_COST_ENGINE_208_DESIGN.md §7.4, in order.';
  END IF;
  UPDATE wardah_internal.mfg_stage_cost_calcs_209
     SET state = 'approved', approved_by = auth.uid(), approved_at = now(), approve_idempotency_key = p_idempotency_key
   WHERE id = v_c.id;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.stage_cost.approve', 'mfg_stage_cost_calc', v_c.id::text,
          jsonb_build_object('state', v_c.state), jsonb_build_object('state', 'approved', 'version_no', v_c.version_no),
          jsonb_build_object('source', 'rpc_approve_stage_cost_209', 'migration', 209));
  RETURN wardah_internal.mfg_sc_calc_json_209(v_c.id) || jsonb_build_object('replayed', false);
END
$fn$;

-- R5: the organization's period-variance classification list (empty when applied; settings guard of M201).
CREATE FUNCTION public.rpc_add_stage_period_variance_reason_209(p_org_id uuid, p_code text, p_label text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_row wardah_internal.mfg_stage_period_variance_reasons_209;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT COALESCE(wardah_internal.manufacturing_settings_can_update_201(p_org_id), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MANUFACTURING_SETTINGS_UPDATE_DENIED';
  END IF;
  IF length(btrim(COALESCE(p_code, ''))) = 0 OR length(btrim(COALESCE(p_label, ''))) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_VARIANCE_REASON_INVALID';
  END IF;
  INSERT INTO wardah_internal.mfg_stage_period_variance_reasons_209 (org_id, code, label, created_by)
  VALUES (p_org_id, btrim(p_code), btrim(p_label), auth.uid()) RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.period_variance_reason.add', 'mfg_stage_period_variance_reason', v_row.id::text,
          to_jsonb(v_row), jsonb_build_object('source', 'rpc_add_stage_period_variance_reason_209', 'migration', 209));
  RETURN to_jsonb(v_row);
END
$fn$;

-- §7.3 step 2 (R5): classify a period variance and record why it is charged to the period. Never approves it.
CREATE FUNCTION public.rpc_classify_stage_period_variance_209(
  p_org_id uuid, p_variance_id uuid, p_reason_id uuid, p_reason_text text, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_v wardah_internal.mfg_stage_period_variances_209;
  v_c wardah_internal.mfg_stage_cost_calcs_209;
  v_prev wardah_internal.mfg_stage_period_variance_classifications_209;
  v_row wardah_internal.mfg_stage_period_variance_classifications_209;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_explicit_209(p_org_id, 'manufacturing.period_variances.classify');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  SELECT * INTO v_v FROM wardah_internal.mfg_stage_period_variances_209 WHERE id = p_variance_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_PERIOD_VARIANCE_NOT_FOUND';
  END IF;
  SELECT * INTO v_c FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_v.calc_id;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, v_c.mo_id);
  SELECT * INTO v_prev FROM wardah_internal.mfg_stage_period_variance_classifications_209
  WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prev.variance_id <> p_variance_id OR v_prev.reason_id <> p_reason_id THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  SELECT * INTO v_c FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_v.calc_id FOR UPDATE;
  IF v_c.state <> 'calculated' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_STATE_INVALID: ' || v_c.state;
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_variance_classifications_209 WHERE variance_id = p_variance_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_PERIOD_VARIANCE_ALREADY_CLASSIFIED';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_variance_reasons_209 WHERE id = p_reason_id AND org_id = p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_VARIANCE_REASON_NOT_FOUND';
  END IF;
  IF length(btrim(COALESCE(p_reason_text, ''))) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_REASON_REQUIRED';
  END IF;
  INSERT INTO wardah_internal.mfg_stage_period_variance_classifications_209 (org_id, variance_id, reason_id, reason_text,
    classified_by, idempotency_key)
  VALUES (p_org_id, p_variance_id, p_reason_id, btrim(p_reason_text), auth.uid(), p_idempotency_key)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.period_variance.classify', 'mfg_stage_period_variance', p_variance_id::text,
          jsonb_build_object('reason_id', p_reason_id, 'amount_cents', v_v.amount_cents, 'calc_id', v_v.calc_id),
          jsonb_build_object('source', 'rpc_classify_stage_period_variance_209', 'migration', 209, 'reason_text', p_reason_text));
  RETURN to_jsonb(v_row) - 'idempotency_key' || jsonb_build_object('replayed', false);
END
$fn$;

-- §7.3 step 3 (R4): the explicit approval of a classified period variance, bound to its calculation version and
-- amount; once per (version, category); never by the drafter.
CREATE FUNCTION public.rpc_approve_stage_period_variance_209(
  p_org_id uuid, p_variance_id uuid, p_amount numeric, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_v wardah_internal.mfg_stage_period_variances_209;
  v_c wardah_internal.mfg_stage_cost_calcs_209;
  v_prev wardah_internal.mfg_stage_period_variance_approvals_209;
  v_row wardah_internal.mfg_stage_period_variance_approvals_209;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_sc_require_explicit_209(p_org_id, 'manufacturing.period_variances.approve');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  SELECT * INTO v_v FROM wardah_internal.mfg_stage_period_variances_209 WHERE id = p_variance_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_PERIOD_VARIANCE_NOT_FOUND';
  END IF;
  SELECT * INTO v_c FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_v.calc_id;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, v_c.mo_id);
  SELECT * INTO v_prev FROM wardah_internal.mfg_stage_period_variance_approvals_209
  WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prev.variance_id <> p_variance_id THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  SELECT * INTO v_c FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = v_v.calc_id FOR UPDATE;
  IF v_c.calculated_by = auth.uid() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'STAGE_COST_SELF_APPROVAL_DENIED';
  END IF;
  IF v_c.state <> 'calculated' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_STATE_INVALID: ' || v_c.state;
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_variance_approvals_209 WHERE variance_id = p_variance_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_PERIOD_VARIANCE_ALREADY_APPROVED';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_variance_classifications_209 WHERE variance_id = p_variance_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED: ' || v_v.category;
  END IF;
  IF p_amount IS NULL OR p_amount * 100 <> v_v.amount_cents THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'STAGE_COST_PERIOD_VARIANCE_AMOUNT_CHANGED: ' || (v_v.amount_cents / 100.0)::numeric(18,2);
  END IF;
  INSERT INTO wardah_internal.mfg_stage_period_variance_approvals_209 (org_id, variance_id, amount_cents, approved_by, idempotency_key)
  VALUES (p_org_id, p_variance_id, v_v.amount_cents, auth.uid(), p_idempotency_key)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.period_variance.approve', 'mfg_stage_period_variance', p_variance_id::text,
          jsonb_build_object('amount_cents', v_v.amount_cents, 'calc_id', v_v.calc_id, 'category', v_v.category),
          jsonb_build_object('source', 'rpc_approve_stage_period_variance_209', 'migration', 209));
  RETURN to_jsonb(v_row) - 'idempotency_key' || jsonb_build_object('replayed', false);
END
$fn$;

-- §7.6: classify the issue variance of one M207 key standing at the end of period P, against the pair the classifier
-- reviewed. Explicit grant of the M207 key (no admin bypass); the server recomputes the pair after the locks.
CREATE FUNCTION public.rpc_classify_issue_variance_period_209(
  p_org_id uuid, p_mo_id uuid, p_stage_id uuid, p_product_id uuid, p_period_start date,
  p_expected numeric, p_net numeric, p_reason_id uuid, p_note text, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_prev wardah_internal.mfg_issue_period_classifications_209;
  v_reason wardah_internal.mfg_issue_variance_reasons_207;
  v_key uuid;
  v_row record;
  v_id uuid;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_issue_require_explicit_207(p_org_id, 'manufacturing.material_variances.classify');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, p_mo_id);
  SELECT * INTO v_prev FROM wardah_internal.mfg_issue_period_classifications_209
  WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prev.key_id IS DISTINCT FROM wardah_internal.mfg_issue_key_id_207(p_mo_id, p_stage_id, p_product_id)
       OR v_prev.period_start <> p_period_start OR v_prev.reason_id <> p_reason_id THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  -- P is a 206 calendar month of the org with a WIP log for the stage.
  PERFORM wardah_internal.mfg_sc_period_209(p_org_id, p_mo_id, p_stage_id, p_period_start, false);
  SELECT * INTO v_reason FROM wardah_internal.mfg_issue_variance_reasons_207 WHERE id = p_reason_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_VARIANCE_REASON_NOT_FOUND';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.products WHERE id = p_product_id AND org_id = p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_VARIANCE_COMPONENT_NOT_FOUND';
  END IF;
  PERFORM wardah_internal.mfg_issue_lock_keys_207(p_org_id, p_mo_id, p_stage_id, ARRAY[p_product_id]);
  v_key := wardah_internal.mfg_issue_key_id_207(p_mo_id, p_stage_id, p_product_id);
  SELECT x.expected, x.net INTO v_row
  FROM wardah_internal.mfg_sc_issue_period_209(p_org_id, p_mo_id, p_stage_id, p_period_start) x WHERE x.key_id = v_key;
  IF v_row.expected IS NULL OR v_row.expected = v_row.net THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_VARIANCE_NONE';
  END IF;
  IF p_expected IS DISTINCT FROM v_row.expected OR p_net IS DISTINCT FROM v_row.net THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'STAGE_COST_ISSUE_VARIANCE_PAIR_CHANGED: ' || trim_scale(v_row.expected) || '/' || trim_scale(v_row.net);
  END IF;
  IF (v_row.net > v_row.expected) <> (v_reason.kind = 'surplus') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_VARIANCE_REASON_KIND_MISMATCH';
  END IF;
  INSERT INTO wardah_internal.mfg_issue_period_classifications_209 (org_id, key_id, period_start, expected_qty, net_qty, reason_id,
    note, classified_by, idempotency_key)
  VALUES (p_org_id, v_key, p_period_start, v_row.expected, v_row.net, p_reason_id, NULLIF(btrim(COALESCE(p_note, '')), ''),
          auth.uid(), p_idempotency_key)
  RETURNING id INTO v_id;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.material_variance.classify_period', 'mfg_issue_key', v_key::text,
          jsonb_build_object('period_start', p_period_start, 'expected', v_row.expected, 'net', v_row.net, 'reason_id', p_reason_id),
          jsonb_build_object('source', 'rpc_classify_issue_variance_period_209', 'migration', 209, 'note', p_note));
  RETURN (SELECT to_jsonb(x) - 'idempotency_key' FROM wardah_internal.mfg_issue_period_classifications_209 x WHERE x.id = v_id)
         || jsonb_build_object('replayed', false);
END
$fn$;

-- Read: every calculation version of an order with live gates for the current drafts, counts, moves, scrap rules and
-- the C7 state of each stage-period that has a calculation.
CREATE FUNCTION public.rpc_get_stage_cost_209(p_org_id uuid, p_mo_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT EXISTS (SELECT 1 FROM unnest(ARRAY['manufacturing.orders.read','manufacturing.costing.calculate','manufacturing.costing.approve',
                   'manufacturing.stage_counts.record','manufacturing.stage_counts.approve','manufacturing.stage_moves.record',
                   'manufacturing.stage_moves.approve']) k
                 WHERE COALESCE(public.has_permission(auth.uid(), p_org_id, k::character varying), false))
     AND NOT EXISTS (SELECT 1 FROM unnest(ARRAY['manufacturing.period_variances.classify','manufacturing.period_variances.approve']) k
                     JOIN public.permissions p ON p.permission_key = k
                     JOIN public.role_permissions rp ON rp.permission_id = p.id
                     JOIN public.roles r ON r.id = rp.role_id AND r.org_id = p_org_id AND r.is_active IS TRUE
                     JOIN public.user_roles ur ON ur.role_id = r.id AND ur.user_id = auth.uid() AND ur.org_id = p_org_id
                       AND (ur.expires_at IS NULL OR ur.expires_at > clock_timestamp())) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'STAGE_COST_PERMISSION_DENIED: manufacturing.orders.read';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.manufacturing_orders WHERE id = p_mo_id AND org_id = p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_MO_NOT_FOUND';
  END IF;
  RETURN jsonb_build_object(
    'mo_id', p_mo_id,
    'calculations', COALESCE((
      SELECT jsonb_agg(wardah_internal.mfg_sc_calc_json_209(c.id)
                       || CASE WHEN c.state IN ('calculated','stale')
                               THEN jsonb_build_object('gates', wardah_internal.mfg_sc_gates_209(c.id, false))
                               ELSE '{}'::jsonb END
                       ORDER BY c.stage_id, c.period_start, c.version_no)
      FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.mo_id = p_mo_id AND c.org_id = p_org_id), '[]'::jsonb),
    'counts', COALESCE((SELECT jsonb_agg(to_jsonb(x) - 'idempotency_key' ORDER BY x.stage_id, x.period_start, x.recorded_at)
                        FROM wardah_internal.mfg_stage_period_counts_209 x WHERE x.mo_id = p_mo_id), '[]'::jsonb),
    'moves', COALESCE((SELECT jsonb_agg(to_jsonb(x) - 'idempotency_key' ORDER BY x.period_start, x.recorded_at)
                       FROM wardah_internal.mfg_stage_moves_209 x WHERE x.mo_id = p_mo_id), '[]'::jsonb),
    'issue_periods', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('stage_id', k.stage_id, 'period_start', k.period_start, 'keys', (
               SELECT COALESCE(jsonb_agg(to_jsonb(x)), '[]'::jsonb)
               FROM wardah_internal.mfg_sc_issue_period_209(p_org_id, p_mo_id, k.stage_id, k.period_start) x))
             ORDER BY k.stage_id, k.period_start)
      FROM (SELECT DISTINCT c.stage_id, c.period_start FROM wardah_internal.mfg_stage_cost_calcs_209 c
            WHERE c.mo_id = p_mo_id AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m
                                                    WHERE m.mo_id = p_mo_id AND m.stage_id = c.stage_id AND m.stage_wip_log_id IS NULL)) k),
      '[]'::jsonb),
    'scrap_rules', COALESCE((SELECT jsonb_agg(to_jsonb(r) - 'idempotency_key' ORDER BY r.level, r.rule_key, r.effective_from)
                             FROM wardah_internal.mfg_scrap_rules_209 r WHERE r.org_id = p_org_id), '[]'::jsonb));
END
$fn$;

DO $grants$
DECLARE
  v_sig text;
BEGIN
  FOR v_sig IN
    SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname LIKE 'rpc\_%\_209' ESCAPE '\'
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', v_sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', v_sig);
  END LOOP;
END
$grants$;

-- ---------------------------------------------------------------------------
-- 6. Postflight.
-- ---------------------------------------------------------------------------
DO $postflight$
DECLARE
  v_sig text;
  v_src text;
BEGIN
  IF (SELECT count(*) FROM public.permissions
      WHERE permission_key IN ('manufacturing.costing.calculate','manufacturing.costing.approve',
                               'manufacturing.period_variances.classify','manufacturing.period_variances.approve',
                               'manufacturing.stage_counts.record','manufacturing.stage_counts.approve',
                               'manufacturing.stage_moves.record','manufacturing.stage_moves.approve')) <> 8 THEN
    RAISE EXCEPTION 'M209_POSTFLIGHT_PERMISSIONS';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure;
  IF position('''manufacturing.period_variances.classify''' IN v_src) = 0
     OR position('''manufacturing.period_variances.approve''' IN v_src) = 0 THEN
    RAISE EXCEPTION 'M209_POSTFLIGHT_TEMPLATE';
  END IF;
  -- D4 (R4): both period-variance RPCs check an explicit grant, never has_permission.
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'public.rpc_classify_stage_period_variance_209(uuid,uuid,uuid,text,uuid)'::regprocedure)
       NOT LIKE '%mfg_sc_require_explicit_209(p_org_id, ''manufacturing.period_variances.classify'')%'
     OR (SELECT prosrc FROM pg_proc WHERE oid = 'public.rpc_approve_stage_period_variance_209(uuid,uuid,numeric,uuid)'::regprocedure)
       NOT LIKE '%mfg_sc_require_explicit_209(p_org_id, ''manufacturing.period_variances.approve'')%' THEN
    RAISE EXCEPTION 'M209_POSTFLIGHT_EXPLICIT_GRANTS';
  END IF;
  FOR v_sig IN
    SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'wardah_internal' AND p.proname LIKE '%\_209' ESCAPE '\'
  LOOP
    IF has_function_privilege('authenticated', v_sig, 'EXECUTE') OR has_function_privilege('anon', v_sig, 'EXECUTE')
       OR has_function_privilege('service_role', v_sig, 'EXECUTE')
       OR (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure) THEN
      RAISE EXCEPTION 'M209_POSTFLIGHT_INTERNAL_EXPOSED: %', v_sig;
    END IF;
  END LOOP;
  FOR v_sig IN
    SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname LIKE 'rpc\_%\_209' ESCAPE '\'
  LOOP
    IF NOT has_function_privilege('authenticated', v_sig, 'EXECUTE') OR has_function_privilege('anon', v_sig, 'EXECUTE')
       OR has_function_privilege('service_role', v_sig, 'EXECUTE')
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure) THEN
      RAISE EXCEPTION 'M209_POSTFLIGHT_RPC_ACL: %', v_sig;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname LIKE 'rpc\_%\_209' ESCAPE '\') <> 12 THEN
    RAISE EXCEPTION 'M209_POSTFLIGHT_RPC_COUNT';
  END IF;
  -- R5 and D4: nothing seeded; R6: no trigger or write on stage_wip_log / stage_costs from 209.
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_variance_reasons_209)
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_scrap_rules_209) THEN
    RAISE EXCEPTION 'M209_POSTFLIGHT_SEEDED';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE p.proname LIKE '%\_209' ESCAPE '\' AND n.nspname IN ('public','wardah_internal')
               AND (p.prosrc ~* 'update\s+public\.stage_wip_log' OR p.prosrc ~* 'insert\s+into\s+public\.stage_wip_log'
                    OR p.prosrc ~* 'public\.stage_costs')) THEN
    RAISE EXCEPTION 'M209_POSTFLIGHT_R6_WRITE';
  END IF;
END
$postflight$;
