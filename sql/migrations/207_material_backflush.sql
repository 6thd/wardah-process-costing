-- 207: Automatic material issue (backflush) on production-quantity approval — stage 3 of #260 / #230 (#234).
--
-- Design and decision record: docs/db/MATERIAL_BACKFLUSH_207_DESIGN.md. Owner decisions, group C, 2026-11-30:
--   C1 P-BACKFLUSH-EVENT  the automatic issue runs when a production record's QUANTITY is approved, in the
--                         same transaction as the approval.
--   C2 P-BACKFLUSH-BASE   expected = qty per unit x (good + spoiled).
--   C3 P-ISSUE-ALLOC      cumulative settlement against the net of earlier issues (default); explicit
--                         allocation of a manual issue to a record is available per organization.
--   C4 P-LOCK             locks at (order, stage, snapshot component) in a fixed order. Owner, 2026-11-30: the
--                         manufacturing order row is taken FOR UPDATE first, so approvals on one order wait
--                         for each other even on different stages or lines (a documented widening). The lock
--                         order MO -> WO is shared with the M192 issue and the M198 work-order update path.
--   C5 P-SUBSTITUTE       a substitute counts on a component only through an approved link and factor.
--   C6 P-RETURN-VALUE     a return of a manual issue is valued at the original issue's cost.
--   C7 P-SHORTAGE-SURPLUS a cost-calculation draft may be saved with an unclassified variance; approval of the
--                         calculation (208) needs every variance classified. The reason list and the
--                         classifying authority stay OPEN pending factory confirmation: 207 seeds no reason.
-- Owner, 2026-11-30, on the proposals: X2 correction by a replacement record, X3 no policy = manual,
-- X5 approval and every component's issue in one transaction (no partial issue).
--
-- Requires 206. Additive except one CREATE OR REPLACE: public.rpc_transition_production_entry_206, whose 206
-- body is fingerprinted in the preflight and carried verbatim apart from the MO row lock and the backflush
-- call. No other existing function, table, grant or trigger changes; one new AFTER INSERT trigger is added on
-- public.material_consumption to carry manual (M192) issues into the issue ledger.
-- No GL here (as in 192 today); completion and posting are stage 5 (#230).
--
-- Transaction: runner-owned. Apply with psql --single-transaction; the file has no BEGIN/COMMIT.
SET LOCAL lock_timeout = '10s';

DO $preflight$
BEGIN
  IF to_regclass('wardah_internal.mfg_issue_movements_207') IS NOT NULL THEN
    RAISE EXCEPTION 'M207_ALREADY_APPLIED';
  END IF;
  IF to_regclass('wardah_internal.mfg_production_records_206') IS NULL
     OR to_regprocedure('public.rpc_record_production_206(uuid,uuid,integer,uuid,numeric,numeric,timestamp with time zone,timestamp with time zone,text,uuid)') IS NULL
     OR to_regprocedure('wardah_internal.mfg_production_lock_mo_206(uuid)') IS NULL
     OR to_regprocedure('wardah_internal.mfg_production_lock_org_shared_206(uuid)') IS NULL THEN
    RAISE EXCEPTION 'M207_REQUIRES_M206';
  END IF;
  IF to_regprocedure('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)') IS NULL
     OR to_regprocedure('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)') IS NULL
     OR to_regprocedure('public.wardah_lock_products_for_stock_write(uuid,uuid[])') IS NULL
     OR to_regprocedure('wardah_internal.manufacturing_settings_can_update_201(uuid)') IS NULL
     OR to_regclass('wardah_internal.material_issue_wo_policies') IS NULL THEN
    RAISE EXCEPTION 'M207_REQUIRES_M191_M192_M201';
  END IF;
  -- The 206 body this file carries. Any other body (a later replacement) stops the migration.
  IF (SELECT md5(prosrc) FROM pg_proc
      WHERE oid = 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'::regprocedure)
     IS DISTINCT FROM '4f7c0a3b4aaa1e0d2721a10be7b9a7e7' THEN
    RAISE EXCEPTION 'M207_FROZEN_M206_TRANSITION_DRIFT';
  END IF;
  IF EXISTS (SELECT 1 FROM public.permissions
             WHERE permission_key IN ('manufacturing.material_issue.return','manufacturing.material_issue.allocate',
                                      'manufacturing.material_substitutes.approve','manufacturing.material_variances.classify')) THEN
    RAISE EXCEPTION 'M207_PERMISSION_KEYS_PRESENT';
  END IF;
  -- The M205 body of create_role_from_template, edited in section 1b.
  IF (SELECT md5(prosrc) FROM pg_proc
      WHERE oid = to_regprocedure('public.create_role_from_template(uuid,uuid,character varying,uuid)'))
     IS DISTINCT FROM '623047de00a980a31499ce9fce303e9d' THEN
    RAISE EXCEPTION 'M207_FROZEN_M205_TEMPLATE_DRIFT';
  END IF;
  -- The M194 WIP guard admits a material-cost change only from the table owner with this GUC; 207 uses it.
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'guard_stage_wip_write_194'
                 AND prosrc LIKE '%wardah.material_issue_wip_194%') THEN
    RAISE EXCEPTION 'M207_REQUIRES_M194_WIP_GUARD';
  END IF;
END
$preflight$;

-- ---------------------------------------------------------------------------
-- 1. Permission catalog (ordinary keys, checked through has_permission).
-- ---------------------------------------------------------------------------
INSERT INTO public.permissions(module_id,resource,resource_ar,action,action_ar,
  permission_key,description,description_ar)
SELECT m.id,v.resource,v.resource_ar,v.action,v.action_ar,v.key,v.description,v.description_ar
FROM public.modules m CROSS JOIN (VALUES
  ('material_issue','صرف المواد','return','إرجاع',
   'manufacturing.material_issue.return',
   'Return part or all of a manual material issue to stock, valued at the original issue cost',
   'إرجاع صرف مواد يدوي كليًا أو جزئيًا إلى المخزن بتكلفة الصرف الأصلي'),
  ('material_issue','صرف المواد','allocate','تخصيص',
   'manufacturing.material_issue.allocate',
   'Allocate a manual material issue to a production record (explicit allocation mode)',
   'تخصيص صرف مواد يدوي لسجل إنتاج (نمط التخصيص الصريح)'),
  ('material_substitutes','بدائل المواد','approve','اعتماد',
   'manufacturing.material_substitutes.approve',
   'Approve a substitute material for a component with a conversion factor',
   'اعتماد مادة بديلة لمكوّن بمعامل تحويل'),
  ('material_variances','فروق المواد','classify','تصنيف',
   'manufacturing.material_variances.classify',
   'Classify a material shortage or surplus with a reason from the company list',
   'تصنيف عجز أو زيادة مواد بسبب من قائمة الشركة')
) v(resource,resource_ar,action,action_ar,key,description,description_ar)
WHERE m.name = 'manufacturing';

-- ---------------------------------------------------------------------------
-- 1b. Template expansion. A wildcard template ('manufacturing.%') must not grant the four new keys:
--     ج7 leaves the classifying authority open until the factory confirms it, so no role may receive
--     manufacturing.material_variances.classify by a template; the other three are new authority over
--     stock value (returns, allocation, substitutes) and follow the same explicit-grant rule. A template
--     that names a key exactly still grants it. As M196, M199, M201 and M205 did, the keys join the
--     exact-name-only list. The body is the M205 body (pinned in the preflight) with exactly two edits
--     made on the pinned text; owner, ACL, SECURITY DEFINER and search_path are those of the existing
--     function (CREATE OR REPLACE from its own pg_get_functiondef).
-- ---------------------------------------------------------------------------
DO $template$
DECLARE
  c_sig CONSTANT text := 'public.create_role_from_template(uuid,uuid,character varying,uuid)';
  c_list_old CONSTANT text := E'''manufacturing.cost_policy.unallocated_policy.manage'')';
  c_list_new CONSTANT text := E'''manufacturing.cost_policy.unallocated_policy.manage'',\n                 ''manufacturing.material_issue.return'',\n                 ''manufacturing.material_issue.allocate'',\n                 ''manufacturing.material_substitutes.approve'',\n                 ''manufacturing.material_variances.classify'')';
  c_note_old CONSTANT text := E'-- Preserve the M175 audit record; M196, M199, M201 and M205 only narrow\n    -- template expansion above.';
  c_note_new CONSTANT text := E'-- Preserve the M175 audit record; M196, M199, M201, M205 and M207 only\n    -- narrow template expansion above.';
  v_src text;
  v_new text;
  v_def text;
BEGIN
  SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(c_sig);
  IF (length(v_src) - length(replace(v_src, c_list_old, ''))) / length(c_list_old) <> 1
     OR (length(v_src) - length(replace(v_src, c_note_old, ''))) / length(c_note_old) <> 1
     OR (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M207_TEMPLATE_BODY_UNEXPECTED';
  END IF;
  v_new := replace(replace(v_src, c_list_old, c_list_new), c_note_old, c_note_new);
  EXECUTE replace(v_def, v_src, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(c_sig)) IS DISTINCT FROM v_new THEN
    RAISE EXCEPTION 'M207_TEMPLATE_BODY_NOT_WRITTEN';
  END IF;
END
$template$;

-- ---------------------------------------------------------------------------
-- 2. Storage. Private schema, no client privileges; the RPCs are the only path.
-- ---------------------------------------------------------------------------

-- X3: no row = manual issue only. One row per organization; per-component overrides below.
CREATE TABLE wardah_internal.mfg_issue_policies_207 (
  org_id uuid PRIMARY KEY,
  default_mode text NOT NULL CHECK (default_mode IN ('manual','backflush')),
  allocation_mode text NOT NULL CHECK (allocation_mode IN ('cumulative','explicit')),
  backflush_warehouse_id uuid REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  version integer NOT NULL CHECK (version > 0),
  updated_by uuid NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE wardah_internal.mfg_issue_policy_items_207 (
  org_id uuid NOT NULL REFERENCES wardah_internal.mfg_issue_policies_207(org_id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  mode text NOT NULL CHECK (mode IN ('manual','backflush')),
  PRIMARY KEY (org_id, product_id)
);
CREATE TABLE wardah_internal.mfg_issue_policy_audit_207 (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id uuid NOT NULL,
  version integer NOT NULL,
  payload jsonb NOT NULL,
  reason text NOT NULL,
  changed_by uuid NOT NULL,
  changed_at timestamptz NOT NULL DEFAULT now()
);

-- C4: the scope key. One row per (order, stage, component product); each snapshot line maps to exactly one
-- key through its stage and product, so a material keeps one balance across a B4 snapshot change.
CREATE TABLE wardah_internal.mfg_issue_keys_207 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  stage_id uuid NOT NULL REFERENCES public.manufacturing_stages(id) ON DELETE RESTRICT,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (mo_id, stage_id, product_id)
);

-- X2: a correction is a new 206 record that replaces an approved one; the original stays as it was.
CREATE TABLE wardah_internal.mfg_record_corrections_207 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  original_record_id uuid NOT NULL REFERENCES wardah_internal.mfg_production_records_206(id) ON DELETE RESTRICT,
  correction_record_id uuid NOT NULL UNIQUE REFERENCES wardah_internal.mfg_production_records_206(id) ON DELETE RESTRICT,
  reason text NOT NULL CHECK (length(btrim(reason)) > 0),
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (original_record_id <> correction_record_id)
);
CREATE INDEX mfg_record_corrections_207_original ON wardah_internal.mfg_record_corrections_207 (original_record_id);

-- C5: approved substitute links. Append-only; the latest row per (component, substitute) at a time decides.
CREATE TABLE wardah_internal.mfg_material_substitutes_207 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  substitute_product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  factor numeric NOT NULL CHECK (factor > 0),
  is_active boolean NOT NULL,
  effective_from timestamptz NOT NULL,
  reason text NOT NULL CHECK (length(btrim(reason)) > 0),
  approved_by uuid NOT NULL,
  approved_at timestamptz NOT NULL DEFAULT now(),
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key),
  CHECK (product_id <> substitute_product_id)
);

-- The issue ledger of a key. Net consumption = manual + backflush - backflush_reversal - return.
-- quantity is in the component's base unit (a substitute's stock quantity x its factor).
CREATE TABLE wardah_internal.mfg_issue_movements_207 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seq bigint GENERATED ALWAYS AS IDENTITY UNIQUE,
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  stage_id uuid NOT NULL,
  key_id uuid NOT NULL REFERENCES wardah_internal.mfg_issue_keys_207(id) ON DELETE RESTRICT,
  kind text NOT NULL CHECK (kind IN ('manual','backflush','backflush_reversal','return')),
  quantity numeric NOT NULL CHECK (quantity > 0),
  stock_product_id uuid NOT NULL,
  stock_quantity numeric NOT NULL CHECK (stock_quantity > 0),
  equivalence_factor numeric NOT NULL DEFAULT 1 CHECK (equivalence_factor > 0),
  value numeric NOT NULL CHECK (value >= 0),
  warehouse_id uuid NOT NULL,
  reservation_id uuid,
  material_consumption_id uuid REFERENCES public.material_consumption(id) ON DELETE RESTRICT,
  record_id uuid REFERENCES wardah_internal.mfg_production_records_206(id) ON DELETE RESTRICT,
  reverses_movement_id uuid UNIQUE REFERENCES wardah_internal.mfg_issue_movements_207(id) ON DELETE RESTRICT,
  substitute_id uuid REFERENCES wardah_internal.mfg_material_substitutes_207(id) ON DELETE RESTRICT,
  stage_wip_log_id uuid,
  stock_result jsonb,
  reason text,
  idempotency_key uuid,
  posting_date date NOT NULL,
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (org_id, idempotency_key),
  CHECK (kind <> 'manual' OR (material_consumption_id IS NOT NULL AND record_id IS NULL AND reverses_movement_id IS NULL)),
  CHECK (kind <> 'backflush' OR (record_id IS NOT NULL AND material_consumption_id IS NULL AND reverses_movement_id IS NULL)),
  CHECK (kind <> 'backflush_reversal' OR (reverses_movement_id IS NOT NULL AND record_id IS NOT NULL)),
  CHECK (kind <> 'return' OR (material_consumption_id IS NOT NULL AND idempotency_key IS NOT NULL
                              AND length(btrim(COALESCE(reason, ''))) > 0))
);
CREATE UNIQUE INDEX mfg_issue_movements_207_manual_once ON wardah_internal.mfg_issue_movements_207 (material_consumption_id)
  WHERE kind = 'manual';
CREATE INDEX mfg_issue_movements_207_key ON wardah_internal.mfg_issue_movements_207 (key_id);
CREATE INDEX mfg_issue_movements_207_record ON wardah_internal.mfg_issue_movements_207 (record_id) WHERE record_id IS NOT NULL;

-- C3 explicit mode: a manual issue allocated to the root of a record's correction chain.
CREATE TABLE wardah_internal.mfg_issue_allocations_207 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  key_id uuid NOT NULL REFERENCES wardah_internal.mfg_issue_keys_207(id) ON DELETE RESTRICT,
  material_consumption_id uuid NOT NULL REFERENCES public.material_consumption(id) ON DELETE RESTRICT,
  root_record_id uuid NOT NULL REFERENCES wardah_internal.mfg_production_records_206(id) ON DELETE RESTRICT,
  quantity numeric NOT NULL CHECK (quantity > 0),
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  idempotency_key uuid NOT NULL,
  UNIQUE (org_id, idempotency_key)
);
-- Codex P2 (downward correction): the part of an allocation released when an approved correction lowers the
-- chain's expected below what is allocated to it. Written only inside that correction's approval, once per
-- allocation and correction; the allocation row itself never changes.
CREATE TABLE wardah_internal.mfg_issue_allocation_releases_207 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id) ON DELETE RESTRICT,
  allocation_id uuid NOT NULL REFERENCES wardah_internal.mfg_issue_allocations_207(id) ON DELETE RESTRICT,
  correction_record_id uuid NOT NULL REFERENCES wardah_internal.mfg_production_records_206(id) ON DELETE RESTRICT,
  quantity numeric NOT NULL CHECK (quantity > 0),
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (allocation_id, correction_record_id)
);
CREATE INDEX mfg_issue_allocation_releases_207_allocation ON wardah_internal.mfg_issue_allocation_releases_207 (allocation_id);

-- C7: the company's reason list. 207 seeds NONE (open pending factory confirmation).
CREATE TABLE wardah_internal.mfg_issue_variance_reasons_207 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  code text NOT NULL CHECK (length(btrim(code)) > 0),
  kind text NOT NULL CHECK (kind IN ('shortage','surplus')),
  label text NOT NULL CHECK (length(btrim(label)) > 0),
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (org_id, code)
);
-- A classification holds the expected and net it was made against; any later change to either makes the
-- key unclassified again.
CREATE TABLE wardah_internal.mfg_issue_variance_classifications_207 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  key_id uuid NOT NULL REFERENCES wardah_internal.mfg_issue_keys_207(id) ON DELETE RESTRICT,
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

-- The stored result of each record approval (read model and replay).
CREATE TABLE wardah_internal.mfg_backflush_results_207 (
  record_id uuid PRIMARY KEY REFERENCES wardah_internal.mfg_production_records_206(id) ON DELETE RESTRICT,
  org_id uuid NOT NULL,
  result jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON wardah_internal.mfg_issue_policies_207, wardah_internal.mfg_issue_policy_items_207,
  wardah_internal.mfg_issue_policy_audit_207, wardah_internal.mfg_issue_keys_207,
  wardah_internal.mfg_record_corrections_207, wardah_internal.mfg_material_substitutes_207,
  wardah_internal.mfg_issue_movements_207, wardah_internal.mfg_issue_allocations_207,
  wardah_internal.mfg_issue_allocation_releases_207,
  wardah_internal.mfg_issue_variance_reasons_207, wardah_internal.mfg_issue_variance_classifications_207,
  wardah_internal.mfg_backflush_results_207
  FROM PUBLIC, anon, authenticated, service_role;

-- History never changes. Rows of an org or order that no longer exists may be removed with it.
CREATE FUNCTION wardah_internal.mfg_issue_append_only_207()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $fn$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_HISTORY_IMMUTABLE: ' || TG_TABLE_NAME;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_issue_append_only_207() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER mfg_issue_policy_audit_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_issue_policy_audit_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();
CREATE TRIGGER mfg_issue_keys_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_issue_keys_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();
CREATE TRIGGER mfg_record_corrections_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_record_corrections_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();
CREATE TRIGGER mfg_material_substitutes_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_material_substitutes_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();
CREATE TRIGGER mfg_issue_movements_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_issue_movements_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();
CREATE TRIGGER mfg_issue_allocations_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_issue_allocations_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();
CREATE TRIGGER mfg_issue_allocation_releases_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_issue_allocation_releases_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();
CREATE TRIGGER mfg_issue_variance_reasons_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_issue_variance_reasons_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();
CREATE TRIGGER mfg_issue_variance_classifications_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_issue_variance_classifications_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();
CREATE TRIGGER mfg_backflush_results_207_immutable BEFORE UPDATE OR DELETE ON wardah_internal.mfg_backflush_results_207
FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_issue_append_only_207();

-- ---------------------------------------------------------------------------
-- 3. Internal helpers (invoker, no client EXECUTE).
-- ---------------------------------------------------------------------------

CREATE FUNCTION wardah_internal.mfg_issue_require_207(p_org uuid, p_key text)
RETURNS void LANGUAGE plpgsql STABLE SET search_path = ''
AS $fn$
BEGIN
  IF NOT COALESCE(public.has_permission(auth.uid(), p_org, p_key::character varying), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_ISSUE_PERMISSION_DENIED: ' || p_key;
  END IF;
END
$fn$;

-- ج7 (owner, 2026-11-30): the classifying authority is open until the factory confirms it, so
-- classification needs an EXPLICIT grant of the key through an active, unexpired role. Unlike
-- has_permission there is no Org Admin or Super Admin bypass (the M196 rule for issue-setup keys):
-- with no role holding the key, nobody can classify, even after a valid reason is added. Naming the
-- authority later is a role grant, which is audited, not a code change.
CREATE FUNCTION wardah_internal.mfg_issue_require_explicit_207(p_org uuid, p_key text)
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
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_ISSUE_EXPLICIT_GRANT_REQUIRED: ' || p_key;
  END IF;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_issue_require_explicit_207(uuid, text) FROM PUBLIC, anon, authenticated, service_role;

-- Product of an item at a time, or NULL (the M191 resolver raises; issue reads must not).
CREATE FUNCTION wardah_internal.mfg_issue_product_of_item_207(p_org uuid, p_item uuid, p_at timestamptz)
RETURNS uuid LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT COALESCE(
    (SELECT m.product_id FROM public.item_product_map m
     WHERE m.org_id = p_org AND m.item_id = p_item AND m.is_active
       AND m.valid_from <= p_at AND (m.valid_to IS NULL OR m.valid_to > p_at)
     ORDER BY m.valid_from DESC LIMIT 1),
    (SELECT p.id FROM public.products p WHERE p.id = p_item AND p.org_id = p_org));
$fn$;

-- Component lines of an order's approved snapshots, with the stage each line is consumed in. A line without
-- an operation belongs to the snapshot's first operation (X8). Lines with zero quantity (REFERENCE) are left out.
-- One snapshot line per (stage, component) (owner review 2026-11-30). The issue balance is kept per
-- (order, stage, component product): M192 manual issues name the product, not a snapshot line, and a
-- material keeps one balance across a B4 snapshot change. A snapshot in which the same component
-- reaches the same stage through two lines would make the per-line split of that balance (explicit
-- allocation, a substitute approved for one line) ambiguous, so its approval is refused. The same
-- material in different stages is allowed: each stage is its own key. Lines without an operation
-- count in the first operation (X8); a line whose product is not resolvable is compared by item.
CREATE FUNCTION wardah_internal.mfg_issue_snapshot_unique_component_207()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $fn$
DECLARE
  v_dup record;
BEGIN
  SELECT o.stage_id, COALESCE(l.product_id,
           wardah_internal.mfg_issue_product_of_item_207(NEW.org_id, l.item_id, COALESCE(NEW.approved_at, now())),
           l.item_id) AS component, count(*) AS n
    INTO v_dup
  FROM wardah_internal.mo_bom_snapshot_lines_206 l
  JOIN wardah_internal.mo_bom_snapshot_operations_206 o ON o.snapshot_id = l.snapshot_id
   AND (o.operation_sequence = l.operation_sequence
        OR (l.operation_sequence IS NULL AND o.operation_sequence =
            (SELECT min(o2.operation_sequence) FROM wardah_internal.mo_bom_snapshot_operations_206 o2
             WHERE o2.snapshot_id = l.snapshot_id)))
  WHERE l.snapshot_id = NEW.id AND l.qty_per_unit <> 0
  GROUP BY 1, 2
  HAVING count(*) > 1
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '23505',
      MESSAGE = 'MFG_SNAPSHOT_COMPONENT_REPEATED_IN_STAGE: ' || v_dup.component::text || ' in stage ' || v_dup.stage_id::text;
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_issue_snapshot_unique_component_207() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_mfg_issue_snapshot_unique_component_207
  BEFORE UPDATE OF status ON wardah_internal.mo_bom_snapshots_206
  FOR EACH ROW WHEN (NEW.status = 'approved' AND OLD.status IS DISTINCT FROM 'approved')
  EXECUTE FUNCTION wardah_internal.mfg_issue_snapshot_unique_component_207();

CREATE FUNCTION wardah_internal.mfg_issue_lines_207(p_mo uuid)
RETURNS TABLE (snapshot_id uuid, operation_sequence integer, stage_id uuid, product_id uuid, qty_per_unit numeric)
LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT l.snapshot_id, o.operation_sequence, o.stage_id,
         COALESCE(l.product_id, wardah_internal.mfg_issue_product_of_item_207(s.org_id, l.item_id, s.approved_at)),
         l.qty_per_unit
  FROM wardah_internal.mo_bom_snapshot_lines_206 l
  JOIN wardah_internal.mo_bom_snapshots_206 s ON s.id = l.snapshot_id AND s.mo_id = p_mo AND s.status = 'approved'
  JOIN wardah_internal.mo_bom_snapshot_operations_206 o ON o.snapshot_id = l.snapshot_id
   AND (o.operation_sequence = l.operation_sequence
        OR (l.operation_sequence IS NULL AND o.operation_sequence =
            (SELECT min(o2.operation_sequence) FROM wardah_internal.mo_bom_snapshot_operations_206 o2
             WHERE o2.snapshot_id = l.snapshot_id)))
  WHERE l.qty_per_unit <> 0;
$fn$;

-- Current approved record versions of an order: approved, and not replaced by an approved correction.
CREATE FUNCTION wardah_internal.mfg_issue_current_records_207(p_mo uuid)
RETURNS TABLE (record_id uuid, snapshot_id uuid, operation_sequence integer, stage_id uuid, quantity numeric)
LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT r.id, r.snapshot_id, r.operation_sequence, r.stage_id, r.good_quantity + r.spoiled_quantity  -- C2
  FROM wardah_internal.mfg_production_records_206 r
  WHERE r.mo_id = p_mo AND r.status = 'approved'
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_record_corrections_207 c
                    JOIN wardah_internal.mfg_production_records_206 n ON n.id = c.correction_record_id
                    WHERE c.original_record_id = r.id AND n.status = 'approved');
$fn$;

-- Expected cumulative quantity of a component in a stage (C2, C3).
CREATE FUNCTION wardah_internal.mfg_issue_expected_207(p_mo uuid, p_stage uuid, p_product uuid)
RETURNS numeric LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT COALESCE(sum(cr.quantity * l.qty_per_unit), 0)
  FROM wardah_internal.mfg_issue_current_records_207(p_mo) cr
  JOIN wardah_internal.mfg_issue_lines_207(p_mo) l
    ON l.snapshot_id = cr.snapshot_id AND l.operation_sequence = cr.operation_sequence AND l.stage_id = cr.stage_id
  WHERE cr.stage_id = p_stage AND l.product_id = p_product;
$fn$;

-- Expected quantity of one record version for a component.
CREATE FUNCTION wardah_internal.mfg_issue_record_expected_207(p_record uuid, p_product uuid)
RETURNS numeric LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT COALESCE(sum((r.good_quantity + r.spoiled_quantity) * l.qty_per_unit), 0)
  FROM wardah_internal.mfg_production_records_206 r
  JOIN wardah_internal.mfg_issue_lines_207(r.mo_id) l
    ON l.snapshot_id = r.snapshot_id AND l.operation_sequence = r.operation_sequence AND l.stage_id = r.stage_id
  WHERE r.id = p_record AND l.product_id = p_product;
$fn$;

-- Net consumption of a key.
CREATE FUNCTION wardah_internal.mfg_issue_net_207(p_key uuid)
RETURNS numeric LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT COALESCE(sum(CASE WHEN m.kind IN ('manual','backflush') THEN m.quantity ELSE -m.quantity END), 0)
  FROM wardah_internal.mfg_issue_movements_207 m WHERE m.key_id = p_key;
$fn$;

-- Codex P2: the part of a manual issue held by explicit allocations that are still live. An allocation
-- whose chain root was withdrawn or rejected can never be approved (a correction needs an approved
-- original), so it no longer holds the material; the row stays as written. The part released by an approved
-- downward correction (mfg_issue_allocation_releases_207) no longer holds it either.
CREATE FUNCTION wardah_internal.mfg_issue_allocation_live_207(p_allocation uuid)
RETURNS numeric LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT a.quantity - COALESCE((SELECT sum(x.quantity) FROM wardah_internal.mfg_issue_allocation_releases_207 x
                                WHERE x.allocation_id = a.id), 0)
  FROM wardah_internal.mfg_issue_allocations_207 a WHERE a.id = p_allocation;
$fn$;
CREATE FUNCTION wardah_internal.mfg_issue_allocated_207(p_consumption uuid)
RETURNS numeric LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT COALESCE(sum(wardah_internal.mfg_issue_allocation_live_207(a.id)), 0)
  FROM wardah_internal.mfg_issue_allocations_207 a
  JOIN wardah_internal.mfg_production_records_206 r ON r.id = a.root_record_id
  WHERE a.material_consumption_id = p_consumption AND r.status NOT IN ('withdrawn','rejected');
$fn$;
-- What a correction chain (by its root) still holds of one key.
CREATE FUNCTION wardah_internal.mfg_issue_root_allocated_207(p_root uuid, p_key uuid)
RETURNS numeric LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT COALESCE(sum(wardah_internal.mfg_issue_allocation_live_207(a.id)), 0)
  FROM wardah_internal.mfg_issue_allocations_207 a WHERE a.root_record_id = p_root AND a.key_id = p_key;
$fn$;

-- Codex P1: posted consumption of an order that is not in the issue ledger and could belong to the given
-- keys (stage unknown or equal; product unknown, equal, or an approved substitute of one). The 207 backfill
-- (section 3b) carries every posted manual issue that has a stage, product and warehouse; what remains is
-- consumption the settlement cannot see, so the automatic issue refuses rather than issue it twice.
CREATE FUNCTION wardah_internal.mfg_issue_unreconciled_207(p_org uuid, p_mo uuid, p_stage uuid, p_products uuid[])
RETURNS bigint LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT count(*) FROM public.material_consumption c
  WHERE c.org_id = p_org AND c.mo_id = p_mo AND c.status = 'POSTED' AND c.consumed_quantity > 0
    AND (c.stage_id IS NULL OR c.stage_id = p_stage)
    AND (c.product_id IS NULL OR c.product_id = ANY(p_products)
         OR EXISTS (SELECT 1 FROM wardah_internal.mfg_material_substitutes_207 s
                    WHERE s.org_id = p_org AND s.substitute_product_id = c.product_id AND s.product_id = ANY(p_products)))
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m
                    WHERE m.material_consumption_id = c.id AND m.kind = 'manual');
$fn$;

-- First record of a correction chain.
CREATE FUNCTION wardah_internal.mfg_record_root_207(p_record uuid)
RETURNS uuid LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  WITH RECURSIVE up(id, depth) AS (
    SELECT p_record, 0
    UNION ALL
    SELECT c.original_record_id, up.depth + 1 FROM up
    JOIN wardah_internal.mfg_record_corrections_207 c ON c.correction_record_id = up.id
    WHERE up.depth < 1000
  )
  SELECT id FROM up ORDER BY depth DESC LIMIT 1;
$fn$;

CREATE FUNCTION wardah_internal.mfg_issue_mode_207(p_org uuid, p_product uuid)
RETURNS text LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT COALESCE(
    (SELECT i.mode FROM wardah_internal.mfg_issue_policy_items_207 i WHERE i.org_id = p_org AND i.product_id = p_product),
    (SELECT p.default_mode FROM wardah_internal.mfg_issue_policies_207 p WHERE p.org_id = p_org),
    'manual');  -- X3
$fn$;

-- Ensure the keys exist, then lock them in the fixed order (stage, product). Callers already hold the MO row.
CREATE FUNCTION wardah_internal.mfg_issue_lock_keys_207(p_org uuid, p_mo uuid, p_stage uuid, p_products uuid[])
RETURNS void LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
DECLARE
  v_n integer;
BEGIN
  INSERT INTO wardah_internal.mfg_issue_keys_207 (org_id, mo_id, stage_id, product_id)
  SELECT p_org, p_mo, p_stage, u.p FROM unnest(p_products) u(p) WHERE u.p IS NOT NULL
  ON CONFLICT (mo_id, stage_id, product_id) DO NOTHING;
  SELECT count(*) INTO v_n FROM (
    SELECT k.id FROM wardah_internal.mfg_issue_keys_207 k
    WHERE k.mo_id = p_mo AND k.stage_id = p_stage AND k.product_id = ANY(p_products) AND k.org_id = p_org
    ORDER BY k.stage_id, k.product_id FOR UPDATE) x;
  IF v_n <> (SELECT count(DISTINCT u.p) FROM unnest(p_products) u(p) WHERE u.p IS NOT NULL) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_KEY_ORG_MISMATCH';
  END IF;
END
$fn$;

CREATE FUNCTION wardah_internal.mfg_issue_key_id_207(p_mo uuid, p_stage uuid, p_product uuid)
RETURNS uuid LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT id FROM wardah_internal.mfg_issue_keys_207 WHERE mo_id = p_mo AND stage_id = p_stage AND product_id = p_product;
$fn$;

-- The one open WIP log of the stage for today, locked (as M192/M195).
-- The stage WIP logs a write touches, locked together in id order (one lock step, after the order row):
--   * the open log of the current period, which receives new issues (unless p_need_current is false);
--   * p_originals: the logs that bore the issues being reversed or returned (Codex P2, cross-period). A
--     reversal or return credits the log that was charged, never the current period's log, so a log is
--     never credited more than it was charged. An original log that is closed, or that cannot be named,
--     refuses the whole write; nothing is moved.
CREATE FUNCTION wardah_internal.mfg_issue_lock_wip_207(p_org uuid, p_mo uuid, p_stage uuid,
                                                       p_originals uuid[] DEFAULT '{}'::uuid[],
                                                       p_need_current boolean DEFAULT true)
RETURNS uuid LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
DECLARE
  v_n integer;
  v_id uuid;
  v_orig uuid[];
  v_w record;
  v_found integer := 0;
BEGIN
  IF array_position(p_originals, NULL) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ORIGINAL_WIP_UNKNOWN',
      HINT = 'The stage WIP log charged by the original issue is not recorded; nothing was moved.';
  END IF;
  v_orig := ARRAY(SELECT DISTINCT u FROM unnest(p_originals) u ORDER BY u);
  IF p_need_current THEN
    SELECT count(*) INTO v_n FROM public.stage_wip_log
    WHERE org_id = p_org AND mo_id = p_mo AND stage_id = p_stage AND COALESCE(is_closed, false) = false
      AND CURRENT_DATE BETWEEN period_start AND period_end;
    IF v_n > 1 THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'AMBIGUOUS_OPEN_STAGE_WIP_LOG';
    END IF;
    SELECT id INTO v_id FROM public.stage_wip_log
    WHERE org_id = p_org AND mo_id = p_mo AND stage_id = p_stage AND COALESCE(is_closed, false) = false
      AND CURRENT_DATE BETWEEN period_start AND period_end;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'OPEN_STAGE_WIP_LOG_NOT_FOUND';
    END IF;
  END IF;
  FOR v_w IN
    SELECT w.id, w.org_id, w.mo_id, w.stage_id, COALESCE(w.is_closed, false) AS is_closed
    FROM public.stage_wip_log w
    WHERE w.id = v_id OR w.id = ANY(v_orig)
    ORDER BY w.id
    FOR UPDATE
  LOOP
    IF v_w.id = v_id AND v_w.is_closed THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'OPEN_STAGE_WIP_LOG_NOT_FOUND';
    END IF;
    IF v_w.id = ANY(v_orig) THEN
      IF (v_w.org_id, v_w.mo_id, v_w.stage_id) IS DISTINCT FROM (p_org, p_mo, p_stage) THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ORIGINAL_WIP_UNKNOWN',
          HINT = 'The recorded stage WIP log belongs to another order or stage; nothing was moved.';
      END IF;
      IF v_w.is_closed THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ORIGINAL_WIP_CLOSED: ' || v_w.id::text,
          HINT = 'The issue was charged to a stage WIP period that is now closed; nothing was moved.';
      END IF;
      v_found := v_found + 1;
    END IF;
  END LOOP;
  IF v_found <> cardinality(v_orig) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ORIGINAL_WIP_UNKNOWN',
      HINT = 'The stage WIP log charged by the original issue no longer exists; nothing was moved.';
  END IF;
  RETURN v_id;
END
$fn$;

-- Change the posted material cost of a WIP log through the M194 owner-and-GUC path.
CREATE FUNCTION wardah_internal.mfg_issue_wip_add_207(p_wip uuid, p_delta numeric)
RETURNS void LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
BEGIN
  PERFORM pg_catalog.set_config('wardah.material_issue_wip_194', p_wip::text, true);
  UPDATE public.stage_wip_log
     SET cost_material = COALESCE(cost_material, 0) + p_delta, updated_at = now(), updated_by = auth.uid()
   WHERE id = p_wip;
  PERFORM pg_catalog.set_config('wardah.material_issue_wip_194', '', true);
END
$fn$;

-- Give back reservation quantity consumed by an issue that is reversed or returned.
CREATE FUNCTION wardah_internal.mfg_issue_credit_reservation_207(p_reservation uuid, p_qty numeric)
RETURNS void LANGUAGE sql VOLATILE SET search_path = ''
AS $fn$
  UPDATE public.material_reservations
     SET quantity_consumed = GREATEST(COALESCE(quantity_consumed, 0) - p_qty, 0),
         status = CASE WHEN status = 'consumed' THEN 'reserved' ELSE status END,
         updated_at = now()
   WHERE id = p_reservation AND status IN ('reserved','consumed');
$fn$;

-- C1-C5, X2, X4, X5: the automatic issue of one approved record, inside its approval transaction.
-- The caller holds the 206 order advisory lock and the order row FOR UPDATE. Lock order from here:
-- issue policy (share) -> M192 work-order policy (share) -> work order -> stage WIP -> keys (stage, product)
-- -> the order's whole reservation set (by id) -> products (by id) -> bins (inside the M191 helpers).
-- Any failure (no stock, no reservation, no WIP) raises, and the approval rolls back with it.
CREATE FUNCTION wardah_internal.mfg_backflush_on_approve_207(p_org uuid, p_record uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $fn$
DECLARE
  v_r wardah_internal.mfg_production_records_206;
  v_mo public.manufacturing_orders;
  v_orig uuid;
  v_root uuid;
  v_policy wardah_internal.mfg_issue_policies_207;
  v_alloc_mode text := 'cumulative';
  v_bf uuid[] := '{}'::uuid[];
  v_rev uuid[] := '{}'::uuid[];
  v_all uuid[];
  v_p uuid;
  v_wo_policy wardah_internal.material_issue_wo_policies;
  v_wo record;
  v_wo_ok boolean := true;
  v_wip uuid;
  v_key uuid;
  v_m wardah_internal.mfg_issue_movements_207;
  v_target numeric;
  v_qty numeric;
  v_left numeric;
  v_take numeric;
  v_res record;
  v_stock jsonb;
  v_cogs numeric;
  v_id uuid;
  v_issued jsonb := '[]'::jsonb;
  v_reversed jsonb := '[]'::jsonb;
  v_result jsonb;
  v_null_line boolean;
  v_k record;
  v_a record;
  v_released jsonb := '[]'::jsonb;
  v_orig_wips uuid[] := '{}'::uuid[];
BEGIN
  SELECT * INTO v_r FROM wardah_internal.mfg_production_records_206 WHERE id = p_record AND org_id = p_org;
  IF NOT FOUND OR v_r.status <> 'approved' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_BACKFLUSH_RECORD_NOT_APPROVED';
  END IF;
  SELECT * INTO v_mo FROM public.manufacturing_orders WHERE id = v_r.mo_id;

  -- X2: a correction replaces an approved record that must still be current.
  SELECT c.original_record_id INTO v_orig FROM wardah_internal.mfg_record_corrections_207 c
  WHERE c.correction_record_id = p_record;
  IF v_orig IS NOT NULL THEN
    IF (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = v_orig) <> 'approved'
       OR EXISTS (SELECT 1 FROM wardah_internal.mfg_record_corrections_207 c
                  JOIN wardah_internal.mfg_production_records_206 n ON n.id = c.correction_record_id
                  WHERE c.original_record_id = v_orig AND n.status = 'approved' AND n.id <> p_record) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_CORRECTION_TARGET_NOT_CURRENT';
    END IF;
  END IF;
  v_root := wardah_internal.mfg_record_root_207(p_record);

  -- Codex P2 (downward correction): when the approved correction expects less of a component than its chain
  -- holds by explicit allocation, the excess is released here, once, newest allocation first, with an audit
  -- row per release. The order row is held FOR UPDATE, which serializes this with allocation and return.
  -- Released material is free again for return, reallocation and settlement; nothing moves in stock or WIP.
  IF v_orig IS NOT NULL THEN
    FOR v_k IN
      SELECT k.id, k.product_id,
             wardah_internal.mfg_issue_root_allocated_207(v_root, k.id)
             - wardah_internal.mfg_issue_record_expected_207(p_record, k.product_id) AS excess
      FROM wardah_internal.mfg_issue_keys_207 k
      WHERE k.id IN (SELECT a.key_id FROM wardah_internal.mfg_issue_allocations_207 a WHERE a.root_record_id = v_root)
      ORDER BY k.id
    LOOP
      CONTINUE WHEN v_k.excess <= 0;
      v_left := v_k.excess;
      FOR v_a IN
        SELECT a.id, a.material_consumption_id, wardah_internal.mfg_issue_allocation_live_207(a.id) AS live
        FROM wardah_internal.mfg_issue_allocations_207 a
        WHERE a.root_record_id = v_root AND a.key_id = v_k.id
        ORDER BY a.created_at DESC, a.id DESC
      LOOP
        EXIT WHEN v_left <= 0;
        CONTINUE WHEN v_a.live <= 0;
        v_take := LEAST(v_left, v_a.live);
        INSERT INTO wardah_internal.mfg_issue_allocation_releases_207 (org_id, mo_id, allocation_id, correction_record_id,
          quantity, created_by)
        VALUES (p_org, v_r.mo_id, v_a.id, p_record, v_take, auth.uid())
        RETURNING id INTO v_id;
        INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
        VALUES (p_org, auth.uid(), 'manufacturing.material_issue.allocation_release', 'material_consumption',
                v_a.material_consumption_id::text,
                jsonb_build_object('release_id', v_id, 'allocation_id', v_a.id, 'quantity', v_take,
                                   'correction_record_id', p_record, 'original_record_id', v_orig, 'root_record_id', v_root,
                                   'product_id', v_k.product_id),
                jsonb_build_object('source', 'mfg_backflush_on_approve_207', 'migration', 207));
        v_released := v_released || jsonb_build_object('release_id', v_id, 'allocation_id', v_a.id,
          'material_consumption_id', v_a.material_consumption_id, 'product_id', v_k.product_id, 'quantity', v_take);
        v_left := v_left - v_take;
      END LOOP;
    END LOOP;
  END IF;

  SELECT * INTO v_policy FROM wardah_internal.mfg_issue_policies_207 WHERE org_id = p_org FOR SHARE;
  IF FOUND THEN
    v_alloc_mode := v_policy.allocation_mode;
  END IF;

  -- Backflush components of this record version.
  SELECT bool_or(l.product_id IS NULL) INTO v_null_line
  FROM wardah_internal.mfg_issue_lines_207(v_r.mo_id) l
  WHERE l.snapshot_id = v_r.snapshot_id AND l.operation_sequence = v_r.operation_sequence AND l.stage_id = v_r.stage_id;
  IF COALESCE(v_null_line, false) AND COALESCE(v_policy.default_mode, 'manual') = 'backflush' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_BACKFLUSH_COMPONENT_PRODUCT_UNRESOLVED';
  END IF;
  SELECT COALESCE(array_agg(DISTINCT l.product_id ORDER BY l.product_id), '{}'::uuid[]) INTO v_bf
  FROM wardah_internal.mfg_issue_lines_207(v_r.mo_id) l
  WHERE l.snapshot_id = v_r.snapshot_id AND l.operation_sequence = v_r.operation_sequence AND l.stage_id = v_r.stage_id
    AND l.product_id IS NOT NULL AND wardah_internal.mfg_issue_mode_207(p_org, l.product_id) = 'backflush';

  IF cardinality(v_bf) > 0
     AND wardah_internal.mfg_issue_unreconciled_207(p_org, v_r.mo_id, v_r.stage_id, v_bf) > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_BACKFLUSH_UNRECONCILED_CONSUMPTION',
      HINT = 'Posted consumption of this order is outside the 207 issue ledger; set these components to manual issue.';
  END IF;

  -- Backflush of the replaced version that is not yet reversed (manual issues are never reversed here).
  IF v_orig IS NOT NULL THEN
    SELECT COALESCE(array_agg(DISTINCT k.product_id ORDER BY k.product_id), '{}'::uuid[]) INTO v_rev
    FROM wardah_internal.mfg_issue_movements_207 m JOIN wardah_internal.mfg_issue_keys_207 k ON k.id = m.key_id
    WHERE m.record_id = v_orig AND m.kind = 'backflush'
      AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 x WHERE x.reverses_movement_id = m.id);
  END IF;

  IF cardinality(v_bf) = 0 AND cardinality(v_rev) = 0 THEN
    v_result := jsonb_build_object('record_id', p_record, 'mode', 'manual', 'issued', '[]'::jsonb,
                                   'reversed', '[]'::jsonb, 'released', v_released, 'stock_movements', 0);
    INSERT INTO wardah_internal.mfg_backflush_results_207 (record_id, org_id, result) VALUES (p_record, p_org, v_result);
    RETURN v_result;
  END IF;
  v_all := ARRAY(SELECT DISTINCT u FROM unnest(v_bf || v_rev) u ORDER BY u);

  -- Work order (M192 eligibility), after the order row: MO -> WO, as M192 and M198.
  IF v_r.work_order_id IS NOT NULL THEN
    SELECT * INTO v_wo_policy FROM wardah_internal.material_issue_wo_policies WHERE org_id = p_org FOR SHARE;
    SELECT id, status INTO v_wo FROM public.work_orders
    WHERE id = v_r.work_order_id AND org_id = p_org AND mo_id = v_r.mo_id FOR UPDATE;
    v_wo_ok := FOUND AND v_wo_policy.org_id IS NOT NULL
               AND COALESCE(v_wo.status::text = ANY(v_wo_policy.allowed_statuses), false);
  END IF;

  -- The current log receives new issues; each reversal credits the log its backflush charged (Codex P2).
  IF v_orig IS NOT NULL THEN
    v_orig_wips := ARRAY(SELECT DISTINCT m.stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207 m
                         WHERE m.record_id = v_orig AND m.kind = 'backflush'
                           AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 x
                                           WHERE x.reverses_movement_id = m.id));
  END IF;
  v_wip := wardah_internal.mfg_issue_lock_wip_207(p_org, v_r.mo_id, v_r.stage_id, v_orig_wips);
  PERFORM wardah_internal.mfg_issue_lock_keys_207(p_org, v_r.mo_id, v_r.stage_id, v_all);
  PERFORM 1 FROM public.material_reservations WHERE org_id = p_org AND mo_id = v_r.mo_id ORDER BY id FOR NO KEY UPDATE;
  PERFORM public.wardah_lock_products_for_stock_write(p_org, v_all);

  -- 1. Reverse the replaced version's backflush at its original quantity and value.
  FOR v_m IN
    SELECT m.* FROM wardah_internal.mfg_issue_movements_207 m
    WHERE v_orig IS NOT NULL AND m.record_id = v_orig AND m.kind = 'backflush'
      AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 x WHERE x.reverses_movement_id = m.id)
    ORDER BY m.id
  LOOP
    v_id := gen_random_uuid();
    v_stock := public.wardah_apply_stock_incoming(p_org, v_m.stock_product_id, v_m.warehouse_id, v_m.stock_quantity,
                 v_m.value / v_m.stock_quantity, 'Material Return', v_r.mo_id, v_mo.order_number, CURRENT_DATE, v_id);
    IF NOT COALESCE((v_stock->>'applied')::boolean, false) THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'STOCK_IN_NOT_APPLIED';
    END IF;
    INSERT INTO wardah_internal.mfg_issue_movements_207 (id, org_id, mo_id, stage_id, key_id, kind, quantity,
      stock_product_id, stock_quantity, equivalence_factor, value, warehouse_id, reservation_id, record_id,
      reverses_movement_id, stage_wip_log_id, stock_result, posting_date, created_by)
    VALUES (v_id, p_org, v_r.mo_id, v_r.stage_id, v_m.key_id, 'backflush_reversal', v_m.quantity,
      v_m.stock_product_id, v_m.stock_quantity, v_m.equivalence_factor, v_m.value, v_m.warehouse_id, v_m.reservation_id,
      p_record, v_m.id, v_m.stage_wip_log_id, v_stock, CURRENT_DATE, auth.uid());
    PERFORM wardah_internal.mfg_issue_wip_add_207(v_m.stage_wip_log_id, -v_m.value);
    IF v_m.reservation_id IS NOT NULL THEN
      PERFORM wardah_internal.mfg_issue_credit_reservation_207(v_m.reservation_id, v_m.stock_quantity);
    END IF;
    v_reversed := v_reversed || jsonb_build_object('movement_id', v_id, 'reverses', v_m.id,
      'product_id', v_m.stock_product_id, 'quantity', v_m.quantity, 'value', v_m.value,
      'stage_wip_log_id', v_m.stage_wip_log_id);
  END LOOP;

  -- 2. The new issue per backflush component (C3).
  FOREACH v_p IN ARRAY v_bf LOOP
    v_key := wardah_internal.mfg_issue_key_id_207(v_r.mo_id, v_r.stage_id, v_p);
    IF v_alloc_mode = 'explicit' THEN
      v_target := wardah_internal.mfg_issue_record_expected_207(p_record, v_p)
                  - wardah_internal.mfg_issue_root_allocated_207(v_root, v_key);
    ELSE
      v_target := wardah_internal.mfg_issue_expected_207(v_r.mo_id, v_r.stage_id, v_p)
                  - wardah_internal.mfg_issue_net_207(v_key);
    END IF;
    v_qty := round(GREATEST(v_target, 0), 6);
    IF v_qty <= 0 THEN
      CONTINUE;
    END IF;
    IF NOT v_wo_ok THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'WORK_ORDER_NOT_ELIGIBLE_FOR_MATERIAL_ISSUE';
    END IF;
    IF v_policy.backflush_warehouse_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_BACKFLUSH_WAREHOUSE_NOT_SET';
    END IF;
    IF (SELECT COALESCE(sum(r.quantity_reserved - COALESCE(r.quantity_consumed, 0) - COALESCE(r.quantity_released, 0)), 0)
        FROM public.material_reservations r
        WHERE r.org_id = p_org AND r.mo_id = v_r.mo_id AND r.status = 'reserved'
          AND COALESCE(r.product_id, wardah_internal.mfg_issue_product_of_item_207(p_org, r.item_id, now())) = v_p) < v_qty THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'BACKFLUSH_EXCEEDS_RESERVATION: ' || v_p::text;
    END IF;
    v_left := v_qty;
    FOR v_res IN
      SELECT r.id, r.quantity_reserved - COALESCE(r.quantity_consumed, 0) - COALESCE(r.quantity_released, 0) AS remaining
      FROM public.material_reservations r
      WHERE r.org_id = p_org AND r.mo_id = v_r.mo_id AND r.status = 'reserved'
        AND COALESCE(r.product_id, wardah_internal.mfg_issue_product_of_item_207(p_org, r.item_id, now())) = v_p
        AND r.quantity_reserved - COALESCE(r.quantity_consumed, 0) - COALESCE(r.quantity_released, 0) > 0
      ORDER BY r.id
    LOOP
      EXIT WHEN v_left <= 0;
      v_take := LEAST(v_left, v_res.remaining);
      v_id := gen_random_uuid();
      v_stock := public.wardah_apply_stock_outgoing(p_org, v_p, v_policy.backflush_warehouse_id, v_take,
                   'Material Consumption', v_r.mo_id, v_mo.order_number, CURRENT_DATE, v_id);
      IF NOT COALESCE((v_stock->>'applied')::boolean, false) THEN
        RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'STOCK_OUT_NOT_APPLIED';
      END IF;
      v_cogs := COALESCE((v_stock->>'cogs')::numeric, 0);
      INSERT INTO wardah_internal.mfg_issue_movements_207 (id, org_id, mo_id, stage_id, key_id, kind, quantity,
        stock_product_id, stock_quantity, value, warehouse_id, reservation_id, record_id, stage_wip_log_id,
        stock_result, posting_date, created_by)
      VALUES (v_id, p_org, v_r.mo_id, v_r.stage_id, v_key, 'backflush', v_take, v_p, v_take, v_cogs,
        v_policy.backflush_warehouse_id, v_res.id, p_record, v_wip, v_stock, CURRENT_DATE, auth.uid());
      PERFORM wardah_internal.mfg_issue_wip_add_207(v_wip, v_cogs);
      UPDATE public.material_reservations
         SET product_id = v_p,
             quantity_consumed = COALESCE(quantity_consumed, 0) + v_take,
             status = CASE WHEN COALESCE(quantity_consumed, 0) + v_take + COALESCE(quantity_released, 0) >= quantity_reserved
                           THEN 'consumed' ELSE 'reserved' END,
             consumed_at = now(), updated_at = now()
       WHERE id = v_res.id;
      v_issued := v_issued || jsonb_build_object('movement_id', v_id, 'product_id', v_p, 'quantity', v_take,
                                                 'value', v_cogs, 'reservation_id', v_res.id);
      v_left := v_left - v_take;
    END LOOP;
  END LOOP;

  v_result := jsonb_build_object('record_id', p_record, 'mode', 'backflush', 'allocation_mode', v_alloc_mode,
    'replaces_record_id', v_orig, 'stage_wip_log_id', v_wip, 'issued', v_issued, 'reversed', v_reversed,
    'released', v_released,
    'stock_movements', jsonb_array_length(v_issued) + jsonb_array_length(v_reversed));
  INSERT INTO wardah_internal.mfg_backflush_results_207 (record_id, org_id, result) VALUES (p_record, p_org, v_result);
  RETURN v_result;
END
$fn$;

-- The approved substitute link in force at a time for a stage of an order (C5): the component it replaces
-- and its factor. More than one candidate component is refused rather than guessed.
CREATE FUNCTION wardah_internal.mfg_issue_substitute_for_207(p_org uuid, p_mo uuid, p_stage uuid, p_product uuid, p_at timestamptz)
RETURNS TABLE (substitute_id uuid, component_id uuid, factor numeric)
LANGUAGE plpgsql STABLE SET search_path = ''
AS $fn$
DECLARE
  v_rows jsonb;
BEGIN
  SELECT COALESCE(jsonb_agg(jsonb_build_object('s', s.id, 'c', s.product_id, 'f', s.factor)), '[]'::jsonb) INTO v_rows
  FROM (
    SELECT DISTINCT ON (x.product_id) x.* FROM wardah_internal.mfg_material_substitutes_207 x
    WHERE x.org_id = p_org AND x.substitute_product_id = p_product AND x.effective_from <= p_at
    ORDER BY x.product_id, x.effective_from DESC, x.approved_at DESC) s
  WHERE s.is_active
    AND EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_lines_207(p_mo) l WHERE l.stage_id = p_stage AND l.product_id = s.product_id);
  IF jsonb_array_length(v_rows) > 1 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_SUBSTITUTE_AMBIGUOUS: ' || p_product::text;
  END IF;
  RETURN QUERY SELECT (e->>'s')::uuid, (e->>'c')::uuid, (e->>'f')::numeric FROM jsonb_array_elements(v_rows) e;
END
$fn$;

-- A manual (M192) issue enters the issue ledger of its key in the same transaction. M192 holds the order row
-- FOR UPDATE; the row is taken again here (a no-op then) so any other writer is serialized the same way.
CREATE FUNCTION wardah_internal.mfg_issue_capture_manual_207()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $fn$
DECLARE
  v_component uuid := NEW.product_id;
  v_factor numeric := 1;
  v_sub uuid;
  v_key uuid;
  v_wip uuid;
  s record;
BEGIN
  PERFORM 1 FROM public.manufacturing_orders WHERE id = NEW.mo_id FOR UPDATE;
  -- Codex P2 (cross-period): the log M192 charges in this same transaction (the one open log of the current
  -- period, already locked by M192), so a later return credits it and not a later period's log.
  SELECT CASE WHEN count(*) = 1 THEN (array_agg(w.id))[1] END INTO v_wip FROM public.stage_wip_log w
  WHERE w.org_id = NEW.org_id AND w.mo_id = NEW.mo_id AND w.stage_id = NEW.stage_id
    AND COALESCE(w.is_closed, false) = false AND CURRENT_DATE BETWEEN w.period_start AND w.period_end;
  IF NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_lines_207(NEW.mo_id) l
                 WHERE l.stage_id = NEW.stage_id AND l.product_id = NEW.product_id) THEN
    SELECT * INTO s FROM wardah_internal.mfg_issue_substitute_for_207(NEW.org_id, NEW.mo_id, NEW.stage_id, NEW.product_id,
                                                                      COALESCE(NEW.consumption_date, now()));
    IF FOUND THEN
      v_component := s.component_id;
      v_factor := s.factor;
      v_sub := s.substitute_id;
    END IF;
  END IF;
  PERFORM wardah_internal.mfg_issue_lock_keys_207(NEW.org_id, NEW.mo_id, NEW.stage_id, ARRAY[v_component]);
  v_key := wardah_internal.mfg_issue_key_id_207(NEW.mo_id, NEW.stage_id, v_component);
  INSERT INTO wardah_internal.mfg_issue_movements_207 (org_id, mo_id, stage_id, key_id, kind, quantity, stock_product_id,
    stock_quantity, equivalence_factor, value, warehouse_id, reservation_id, material_consumption_id, substitute_id,
    stage_wip_log_id, posting_date, created_by)
  VALUES (NEW.org_id, NEW.mo_id, NEW.stage_id, v_key, 'manual', NEW.consumed_quantity * v_factor, NEW.product_id,
    NEW.consumed_quantity, v_factor, COALESCE(NEW.total_cost, 0), NEW.warehouse_id, NEW.reservation_id, NEW.id, v_sub,
    v_wip, COALESCE(NEW.consumption_date, now())::date, NEW.created_by);
  RETURN NULL;
END
$fn$;
CREATE TRIGGER zz_mfg_issue_capture_manual_207 AFTER INSERT ON public.material_consumption
FOR EACH ROW WHEN (NEW.consumption_type = 'MANUAL' AND NEW.stage_id IS NOT NULL AND NEW.product_id IS NOT NULL
                   AND NEW.warehouse_id IS NOT NULL AND NEW.consumed_quantity > 0)
EXECUTE FUNCTION wardah_internal.mfg_issue_capture_manual_207();

-- 3b. Codex P1: manual issues posted before 207 enter the ledger once, as the trigger above would have
-- captured them, with no new stock, reservation or WIP movement (M192 already made those). No substitute
-- link exists yet, so each lands on its own product's key at factor 1. Its WIP log is the one log of its
-- order and stage whose period holds its posting date (M192 charged the log of that day); with none or more
-- than one, it stays unnamed and a return of it is refused (MFG_ISSUE_ORIGINAL_WIP_UNKNOWN), never guessed.
-- Posted consumption without a stage,
-- product or warehouse, or of another type, stays outside and blocks backflush of the keys it may touch
-- (mfg_issue_unreconciled_207).
INSERT INTO wardah_internal.mfg_issue_keys_207 (org_id, mo_id, stage_id, product_id)
SELECT DISTINCT c.org_id, c.mo_id, c.stage_id, c.product_id FROM public.material_consumption c
WHERE c.consumption_type = 'MANUAL' AND c.status = 'POSTED' AND c.stage_id IS NOT NULL AND c.product_id IS NOT NULL
  AND c.warehouse_id IS NOT NULL AND c.consumed_quantity > 0
ON CONFLICT (mo_id, stage_id, product_id) DO NOTHING;
INSERT INTO wardah_internal.mfg_issue_movements_207 (org_id, mo_id, stage_id, key_id, kind, quantity, stock_product_id,
  stock_quantity, equivalence_factor, value, warehouse_id, reservation_id, material_consumption_id, stage_wip_log_id,
  reason, posting_date, created_by, created_at)
SELECT c.org_id, c.mo_id, c.stage_id, k.id AS key_id, 'manual' AS kind, c.consumed_quantity AS quantity,
       c.product_id AS stock_product_id, c.consumed_quantity AS stock_quantity, 1 AS equivalence_factor,
       COALESCE(c.total_cost, 0) AS value, c.warehouse_id, c.reservation_id, c.id AS material_consumption_id,
       (SELECT CASE WHEN count(*) = 1 THEN (array_agg(w.id))[1] END FROM public.stage_wip_log w
        WHERE w.org_id = c.org_id AND w.mo_id = c.mo_id AND w.stage_id = c.stage_id
          AND COALESCE(c.consumption_date, c.created_at, now())::date BETWEEN w.period_start AND w.period_end)
         AS stage_wip_log_id,
       'posted before 207' AS reason, COALESCE(c.consumption_date, c.created_at, now())::date AS posting_date,
       c.created_by, COALESCE(c.created_at, now()) AS created_at
FROM public.material_consumption c
JOIN wardah_internal.mfg_issue_keys_207 k ON k.mo_id = c.mo_id AND k.stage_id = c.stage_id AND k.product_id = c.product_id
WHERE c.consumption_type = 'MANUAL' AND c.status = 'POSTED' AND c.consumed_quantity > 0 AND c.warehouse_id IS NOT NULL
ORDER BY COALESCE(c.consumption_date, c.created_at), c.id;

-- C7: expected, net and classification state of every component touched in an order (optionally one stage).
-- unclassified = a non-zero variance with no classification made against the current expected and net.
CREATE FUNCTION wardah_internal.mfg_issue_variances_207(p_org uuid, p_mo uuid, p_stage uuid DEFAULT NULL)
RETURNS TABLE (stage_id uuid, product_id uuid, key_id uuid, expected numeric, net numeric, variance numeric,
               variance_kind text, unclassified boolean, classification_id uuid)
LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  WITH u AS (
    SELECT l.stage_id, l.product_id FROM wardah_internal.mfg_issue_current_records_207(p_mo) cr
    JOIN wardah_internal.mfg_issue_lines_207(p_mo) l
      ON l.snapshot_id = cr.snapshot_id AND l.operation_sequence = cr.operation_sequence AND l.stage_id = cr.stage_id
    WHERE l.product_id IS NOT NULL
    UNION
    SELECT k.stage_id, k.product_id FROM wardah_internal.mfg_issue_keys_207 k WHERE k.mo_id = p_mo AND k.org_id = p_org
  ), v AS (
    SELECT u.stage_id, u.product_id, k.id AS key_id,
           round(wardah_internal.mfg_issue_expected_207(p_mo, u.stage_id, u.product_id), 6) AS expected,
           round(CASE WHEN k.id IS NULL THEN 0 ELSE wardah_internal.mfg_issue_net_207(k.id) END, 6) AS net
    FROM u LEFT JOIN wardah_internal.mfg_issue_keys_207 k
      ON k.mo_id = p_mo AND k.stage_id = u.stage_id AND k.product_id = u.product_id
    WHERE p_stage IS NULL OR u.stage_id = p_stage
  )
  SELECT v.stage_id, v.product_id, v.key_id, v.expected, v.net, v.net - v.expected,
         CASE WHEN v.net > v.expected THEN 'surplus' WHEN v.net < v.expected THEN 'shortage' ELSE 'none' END,
         v.net <> v.expected AND c.id IS NULL, c.id
  FROM v LEFT JOIN LATERAL (
    SELECT x.id FROM wardah_internal.mfg_issue_variance_classifications_207 x
    WHERE x.key_id = v.key_id AND x.expected_qty = v.expected AND x.net_qty = v.net
    ORDER BY x.classified_at DESC LIMIT 1) c ON true
  ORDER BY v.stage_id, v.product_id;
$fn$;

-- C7 gate for 208: approval of a stage cost calculation requires zero here; saving a draft does not.
CREATE FUNCTION wardah_internal.mfg_issue_unclassified_count_207(p_org uuid, p_mo uuid, p_stage uuid)
RETURNS integer LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT count(*)::integer FROM wardah_internal.mfg_issue_variances_207(p_org, p_mo, p_stage) v WHERE v.unclassified;
$fn$;

DO $revoke$
DECLARE
  v_sig text;
BEGIN
  FOR v_sig IN
    SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'wardah_internal' AND p.proname LIKE '%\_207' ESCAPE '\'
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', v_sig);
  END LOOP;
END
$revoke$;

-- ---------------------------------------------------------------------------
-- 4. C1: the 206 transition, verbatim except (a) the order row FOR UPDATE right after the 206 order advisory
--    lock, for records (C4, owner 2026-11-30), and (b) the backflush in the same transaction on approval.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.rpc_transition_production_entry_206(
  p_org_id uuid, p_kind text, p_entry_id uuid, p_action text, p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_table text;
  v_approve_key text;
  v_row jsonb;
  v_status text;
  v_recorder uuid;
  v_is_late boolean;
  v_mo uuid;
  v_to text;
  v_late_ok boolean := false;
  v_backflush jsonb;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF p_kind = 'record' THEN
    v_table := 'mfg_production_records_206';
    v_approve_key := 'manufacturing.production_records.approve';
  ELSIF p_kind = 'input' THEN
    v_table := 'mfg_production_inputs_206';
    v_approve_key := 'manufacturing.production_inputs.approve';
  ELSE
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_KIND_INVALID';
  END IF;
  IF p_action IS NULL OR p_action NOT IN ('submit','withdraw','approve','reject') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_ACTION_INVALID';
  END IF;
  EXECUTE format('SELECT mo_id FROM wardah_internal.%I WHERE id = $1 AND org_id = $2', v_table)
  INTO v_mo USING p_entry_id, p_org_id;
  IF v_mo IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_ENTRY_NOT_FOUND';
  END IF;
  PERFORM wardah_internal.mfg_production_lock_mo_206(v_mo);
  -- 207 (C4): 206 advisory key, then the order row exclusively, never shared first (no upgrade).
  IF p_kind = 'record' THEN
    PERFORM 1 FROM public.manufacturing_orders WHERE id = v_mo AND org_id = p_org_id FOR UPDATE;
  END IF;
  EXECUTE format('SELECT to_jsonb(t) FROM wardah_internal.%I t WHERE id = $1 FOR UPDATE', v_table)
  INTO v_row USING p_entry_id;
  v_status := v_row->>'status';
  v_recorder := (v_row->>'recorded_by')::uuid;
  v_is_late := (v_row->>'is_late')::boolean;
  IF p_action IN ('submit','withdraw') THEN
    IF v_recorder IS DISTINCT FROM auth.uid() THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_PRODUCTION_NOT_RECORDER';
    END IF;
    IF p_action = 'submit' AND v_status <> 'draft'
       OR p_action = 'withdraw' AND v_status NOT IN ('draft','submitted') THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_PRODUCTION_STATUS_INVALID: ' || v_status;
    END IF;
    IF p_action = 'withdraw' AND length(btrim(COALESCE(p_reason, ''))) = 0 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_REASON_REQUIRED';
    END IF;
    v_to := CASE p_action WHEN 'submit' THEN 'submitted' ELSE 'withdrawn' END;
    EXECUTE format('UPDATE wardah_internal.%I SET status = $2, submitted_at = CASE WHEN $2 = ''submitted'' THEN now() ELSE submitted_at END, decision_reason = CASE WHEN $2 = ''withdrawn'' THEN $3 ELSE decision_reason END WHERE id = $1', v_table)
    USING p_entry_id, v_to, p_reason;
  ELSE
    PERFORM wardah_internal.mfg_production_require_206(p_org_id, v_approve_key);
    IF v_recorder = auth.uid() THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_PRODUCTION_SELF_APPROVAL_DENIED';
    END IF;
    IF v_status <> 'submitted' THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_PRODUCTION_STATUS_INVALID: ' || v_status;
    END IF;
    IF p_action = 'reject' AND length(btrim(COALESCE(p_reason, ''))) = 0 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_REASON_REQUIRED';
    END IF;
    IF p_action = 'approve' AND p_kind = 'record' THEN
      PERFORM wardah_internal.mfg_production_check_work_order_206(p_org_id, v_mo, (v_row->>'work_order_id')::uuid,
        (v_row->>'snapshot_id')::uuid, (v_row->>'operation_sequence')::integer);
    END IF;
    IF p_action = 'approve' AND v_is_late THEN
      PERFORM wardah_internal.mfg_production_require_206(p_org_id, 'manufacturing.production_records.approve_late');
      IF length(btrim(COALESCE(p_reason, ''))) = 0 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_LATE_REASON_REQUIRED';
      END IF;
      v_late_ok := true;
    END IF;
    v_to := CASE p_action WHEN 'approve' THEN 'approved' ELSE 'rejected' END;
    EXECUTE format('UPDATE wardah_internal.%I SET status = $2, decided_by = $3, decided_at = now(), decision_reason = $4, late_approval = $5 WHERE id = $1', v_table)
    USING p_entry_id, v_to, auth.uid(), NULLIF(btrim(COALESCE(p_reason, '')), ''), v_late_ok;
    -- 207 (C1, X5): the automatic issue in the approval's own transaction; any failure undoes the approval.
    IF p_action = 'approve' AND p_kind = 'record' THEN
      v_backflush := wardah_internal.mfg_backflush_on_approve_207(p_org_id, p_entry_id);
    END IF;
  END IF;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
  VALUES (p_org_id, auth.uid(), format('manufacturing.production_%s.%s', p_kind, p_action),
          'mfg_production_' || p_kind, p_entry_id::text,
          jsonb_build_object('status', v_status), jsonb_build_object('status', v_to, 'late_approval', v_late_ok),
          jsonb_build_object('source', 'rpc_transition_production_entry_206', 'migration', 206, 'reason', p_reason,
                             'backflush', v_backflush));
  EXECUTE format('SELECT to_jsonb(t) - ''idempotency_key'' FROM wardah_internal.%I t WHERE id = $1', v_table)
  INTO v_row USING p_entry_id;
  IF v_backflush IS NOT NULL THEN
    v_row := v_row || jsonb_build_object('backflush', v_backflush);
  END IF;
  RETURN v_row;
END
$fn$;

-- ---------------------------------------------------------------------------
-- 5. Public RPCs (authenticated only; each SECURITY DEFINER guarded by wardah_assert_org_member).
-- ---------------------------------------------------------------------------

-- Issue policy (X3: absent = manual). Same guard as the other manufacturing settings writers (M201).
CREATE FUNCTION public.rpc_set_mfg_issue_policy_207(
  p_org_id uuid, p_default_mode text, p_allocation_mode text, p_backflush_warehouse_id uuid,
  p_item_modes jsonb, p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_version integer;
  v_any_backflush boolean;
  v_payload jsonb;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT COALESCE(wardah_internal.manufacturing_settings_can_update_201(p_org_id), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_ISSUE_PERMISSION_DENIED: manufacturing.settings.update';
  END IF;
  IF p_default_mode IS NULL OR p_default_mode NOT IN ('manual','backflush')
     OR p_allocation_mode IS NULL OR p_allocation_mode NOT IN ('cumulative','explicit') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_POLICY_INVALID';
  END IF;
  IF length(btrim(COALESCE(p_reason, ''))) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_REASON_REQUIRED';
  END IF;
  p_item_modes := COALESCE(p_item_modes, '{}'::jsonb);
  IF jsonb_typeof(p_item_modes) <> 'object'
     OR EXISTS (SELECT 1 FROM jsonb_each(p_item_modes) e
                WHERE jsonb_typeof(e.value) <> 'string' OR e.value #>> '{}' NOT IN ('manual','backflush')
                   OR e.key !~ '^[0-9a-fA-F-]{36}$'
                   OR NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = e.key::uuid AND p.org_id = p_org_id)) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_POLICY_ITEMS_INVALID';
  END IF;
  v_any_backflush := p_default_mode = 'backflush'
    OR EXISTS (SELECT 1 FROM jsonb_each_text(p_item_modes) e WHERE e.value = 'backflush');
  IF v_any_backflush AND (p_backflush_warehouse_id IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.warehouses w WHERE w.id = p_backflush_warehouse_id AND w.org_id = p_org_id)) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_BACKFLUSH_WAREHOUSE_REQUIRED';
  END IF;
  PERFORM 1 FROM wardah_internal.mfg_issue_policies_207 WHERE org_id = p_org_id FOR UPDATE;
  INSERT INTO wardah_internal.mfg_issue_policies_207 (org_id, default_mode, allocation_mode, backflush_warehouse_id,
                                                      version, updated_by)
  VALUES (p_org_id, p_default_mode, p_allocation_mode, p_backflush_warehouse_id, 1, auth.uid())
  ON CONFLICT (org_id) DO UPDATE SET default_mode = EXCLUDED.default_mode, allocation_mode = EXCLUDED.allocation_mode,
    backflush_warehouse_id = EXCLUDED.backflush_warehouse_id,
    version = wardah_internal.mfg_issue_policies_207.version + 1, updated_by = auth.uid(), updated_at = now()
  RETURNING version INTO v_version;
  DELETE FROM wardah_internal.mfg_issue_policy_items_207 WHERE org_id = p_org_id;
  INSERT INTO wardah_internal.mfg_issue_policy_items_207 (org_id, product_id, mode)
  SELECT p_org_id, e.key::uuid, e.value FROM jsonb_each_text(p_item_modes) e;
  v_payload := jsonb_build_object('default_mode', p_default_mode, 'allocation_mode', p_allocation_mode,
                                  'backflush_warehouse_id', p_backflush_warehouse_id, 'item_modes', p_item_modes);
  INSERT INTO wardah_internal.mfg_issue_policy_audit_207 (org_id, version, payload, reason, changed_by)
  VALUES (p_org_id, v_version, v_payload, btrim(p_reason), auth.uid());
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.issue_policy.set', 'mfg_issue_policy', p_org_id::text, v_payload,
          jsonb_build_object('source', 'rpc_set_mfg_issue_policy_207', 'migration', 207, 'version', v_version, 'reason', p_reason));
  RETURN v_payload || jsonb_build_object('version', v_version);
END
$fn$;

-- X2: record a correction of an approved record. The correction is an ordinary 206 record (same stage,
-- operation, work order and execution interval; new quantities) that goes through submit and approval by
-- another user; on approval the replaced version's backflush is reversed and the difference is issued.
CREATE FUNCTION public.rpc_correct_production_record_207(
  p_org_id uuid, p_record_id uuid, p_good_quantity numeric, p_spoiled_quantity numeric, p_reason text,
  p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_o wardah_internal.mfg_production_records_206;
  v_existing wardah_internal.mfg_production_records_206;
  v_link wardah_internal.mfg_record_corrections_207;
  v_new jsonb;
  v_new_id uuid;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_production_require_206(p_org_id, 'manufacturing.production_records.record');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  IF length(btrim(COALESCE(p_reason, ''))) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_REASON_REQUIRED';
  END IF;
  SELECT * INTO v_o FROM wardah_internal.mfg_production_records_206 WHERE id = p_record_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_ENTRY_NOT_FOUND';
  END IF;
  -- The 206 lock order (org shared, then order); rpc_record_production_206 takes the same keys again.
  PERFORM wardah_internal.mfg_production_lock_org_shared_206(p_org_id);
  PERFORM wardah_internal.mfg_production_lock_mo_206(v_o.mo_id);
  SELECT * INTO v_existing FROM wardah_internal.mfg_production_records_206
  WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    SELECT * INTO v_link FROM wardah_internal.mfg_record_corrections_207 WHERE correction_record_id = v_existing.id;
    IF NOT FOUND OR v_link.original_record_id <> p_record_id
       OR v_existing.good_quantity IS DISTINCT FROM p_good_quantity
       OR v_existing.spoiled_quantity IS DISTINCT FROM COALESCE(p_spoiled_quantity, 0)
       OR v_link.reason IS DISTINCT FROM btrim(p_reason) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN (to_jsonb(v_existing) - 'idempotency_key')
           || jsonb_build_object('replayed', true, 'corrects_record_id', p_record_id);
  END IF;
  IF v_o.status <> 'approved' OR EXISTS (
       SELECT 1 FROM wardah_internal.mfg_record_corrections_207 c
       JOIN wardah_internal.mfg_production_records_206 n ON n.id = c.correction_record_id
       WHERE c.original_record_id = p_record_id AND n.status IN ('draft','submitted','approved')) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_CORRECTION_TARGET_NOT_CURRENT';
  END IF;
  v_new := public.rpc_record_production_206(p_org_id, v_o.mo_id, v_o.operation_sequence, v_o.work_order_id,
             p_good_quantity, p_spoiled_quantity, v_o.executed_from, v_o.executed_to, btrim(p_reason), p_idempotency_key);
  v_new_id := (v_new->>'id')::uuid;
  IF (SELECT stage_id FROM wardah_internal.mfg_production_records_206 WHERE id = v_new_id) IS DISTINCT FROM v_o.stage_id
     OR (SELECT snapshot_id FROM wardah_internal.mfg_production_records_206 WHERE id = v_new_id) IS DISTINCT FROM v_o.snapshot_id THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_CORRECTION_SCOPE_CHANGED';
  END IF;
  INSERT INTO wardah_internal.mfg_record_corrections_207 (org_id, mo_id, original_record_id, correction_record_id, reason, created_by)
  VALUES (p_org_id, v_o.mo_id, p_record_id, v_new_id, btrim(p_reason), auth.uid());
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.production_record.correct', 'mfg_production_record', v_new_id::text,
          jsonb_build_object('record_id', p_record_id, 'good', v_o.good_quantity, 'spoiled', v_o.spoiled_quantity),
          jsonb_build_object('record_id', v_new_id, 'good', p_good_quantity, 'spoiled', COALESCE(p_spoiled_quantity, 0)),
          jsonb_build_object('source', 'rpc_correct_production_record_207', 'migration', 207, 'reason', p_reason));
  RETURN v_new || jsonb_build_object('corrects_record_id', p_record_id);
END
$fn$;

-- C6: return of a manual issue, valued at the original issue's unit cost, to the original warehouse.
CREATE FUNCTION public.rpc_return_material_issue_207(
  p_org_id uuid, p_consumption_id uuid, p_quantity numeric, p_reason text, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_c public.material_consumption;
  v_manual wardah_internal.mfg_issue_movements_207;
  v_prev wardah_internal.mfg_issue_movements_207;
  v_order_number text;
  v_qty numeric;
  v_returned numeric;
  v_allocated numeric;
  v_value numeric;
  v_wip uuid;
  v_id uuid := gen_random_uuid();
  v_stock jsonb;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_issue_require_207(p_org_id, 'manufacturing.material_issue.return');
  IF p_idempotency_key IS NULL OR length(btrim(COALESCE(p_reason, ''))) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_RETURN_KEY_AND_REASON_REQUIRED';
  END IF;
  v_qty := round(p_quantity, 6);
  IF v_qty IS NULL OR v_qty <= 0 OR v_qty <> p_quantity THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_RETURN_QUANTITY_INVALID';
  END IF;
  SELECT * INTO v_c FROM public.material_consumption WHERE id = p_consumption_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_CONSUMPTION_NOT_FOUND';
  END IF;
  SELECT order_number INTO v_order_number FROM public.manufacturing_orders
  WHERE id = v_c.mo_id AND org_id = p_org_id FOR UPDATE;
  SELECT * INTO v_prev FROM wardah_internal.mfg_issue_movements_207
  WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prev.kind <> 'return' OR v_prev.material_consumption_id <> p_consumption_id OR v_prev.stock_quantity <> v_qty THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  SELECT * INTO v_manual FROM wardah_internal.mfg_issue_movements_207
  WHERE material_consumption_id = p_consumption_id AND kind = 'manual';
  IF NOT FOUND OR v_c.status <> 'POSTED' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_NOT_A_POSTED_MANUAL_ISSUE';
  END IF;
  -- Codex P2 (cross-period): the return credits the WIP log the issue charged; a closed one refuses.
  PERFORM wardah_internal.mfg_issue_lock_wip_207(p_org_id, v_c.mo_id, v_c.stage_id,
                                                 ARRAY[v_manual.stage_wip_log_id], false);
  v_wip := v_manual.stage_wip_log_id;
  PERFORM 1 FROM wardah_internal.mfg_issue_keys_207 WHERE id = v_manual.key_id FOR UPDATE;
  PERFORM 1 FROM public.material_reservations WHERE org_id = p_org_id AND mo_id = v_c.mo_id ORDER BY id FOR NO KEY UPDATE;
  PERFORM public.wardah_lock_products_for_stock_write(p_org_id, ARRAY[v_c.product_id]);
  SELECT COALESCE(sum(stock_quantity), 0) INTO v_returned FROM wardah_internal.mfg_issue_movements_207
  WHERE material_consumption_id = p_consumption_id AND kind = 'return';
  v_allocated := wardah_internal.mfg_issue_allocated_207(p_consumption_id);
  IF (v_returned + v_qty) * v_manual.equivalence_factor + v_allocated > v_manual.quantity THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_RETURN_EXCEEDS_ISSUE';
  END IF;
  -- C6: the original cost, not today's average.
  v_value := v_qty * v_manual.value / v_manual.stock_quantity;
  v_stock := public.wardah_apply_stock_incoming(p_org_id, v_c.product_id, v_c.warehouse_id, v_qty,
               v_manual.value / v_manual.stock_quantity, 'Material Return', v_c.mo_id, v_order_number, CURRENT_DATE, v_id);
  IF NOT COALESCE((v_stock->>'applied')::boolean, false) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'STOCK_IN_NOT_APPLIED';
  END IF;
  INSERT INTO wardah_internal.mfg_issue_movements_207 (id, org_id, mo_id, stage_id, key_id, kind, quantity, stock_product_id,
    stock_quantity, equivalence_factor, value, warehouse_id, reservation_id, material_consumption_id, substitute_id,
    stage_wip_log_id, stock_result, reason, idempotency_key, posting_date, created_by)
  VALUES (v_id, p_org_id, v_c.mo_id, v_c.stage_id, v_manual.key_id, 'return', v_qty * v_manual.equivalence_factor,
    v_c.product_id, v_qty, v_manual.equivalence_factor, v_value, v_c.warehouse_id, v_c.reservation_id, p_consumption_id,
    v_manual.substitute_id, v_wip, v_stock, btrim(p_reason), p_idempotency_key, CURRENT_DATE, auth.uid());
  PERFORM wardah_internal.mfg_issue_wip_add_207(v_wip, -v_value);
  IF v_c.reservation_id IS NOT NULL THEN
    PERFORM wardah_internal.mfg_issue_credit_reservation_207(v_c.reservation_id, v_qty);
  END IF;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.material_issue.return', 'material_consumption', p_consumption_id::text,
          jsonb_build_object('movement_id', v_id, 'quantity', v_qty, 'value', v_value),
          jsonb_build_object('source', 'rpc_return_material_issue_207', 'migration', 207, 'reason', p_reason));
  RETURN (SELECT to_jsonb(m) - 'idempotency_key' FROM wardah_internal.mfg_issue_movements_207 m WHERE m.id = v_id)
         || jsonb_build_object('replayed', false);
END
$fn$;

-- C3 explicit mode: allocate (part of) a manual issue to a record that is not yet approved.
CREATE FUNCTION public.rpc_allocate_material_issue_207(
  p_org_id uuid, p_consumption_id uuid, p_record_id uuid, p_quantity numeric, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_c public.material_consumption;
  v_r wardah_internal.mfg_production_records_206;
  v_manual wardah_internal.mfg_issue_movements_207;
  v_prev wardah_internal.mfg_issue_allocations_207;
  v_product uuid;
  v_used numeric;
  v_returned numeric;
  v_id uuid;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_issue_require_207(p_org_id, 'manufacturing.material_issue.allocate');
  IF p_idempotency_key IS NULL OR p_quantity IS NULL OR p_quantity <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_ALLOCATION_INVALID';
  END IF;
  SELECT * INTO v_c FROM public.material_consumption WHERE id = p_consumption_id AND org_id = p_org_id;
  SELECT * INTO v_r FROM wardah_internal.mfg_production_records_206 WHERE id = p_record_id AND org_id = p_org_id;
  IF v_c.id IS NULL OR v_r.id IS NULL OR v_c.mo_id <> v_r.mo_id OR v_c.stage_id IS DISTINCT FROM v_r.stage_id THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_ALLOCATION_SCOPE_INVALID';
  END IF;
  PERFORM wardah_internal.mfg_production_lock_mo_206(v_r.mo_id);
  PERFORM 1 FROM public.manufacturing_orders WHERE id = v_r.mo_id FOR UPDATE;
  SELECT * INTO v_prev FROM wardah_internal.mfg_issue_allocations_207 WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prev.material_consumption_id <> p_consumption_id OR v_prev.quantity <> p_quantity
       OR v_prev.root_record_id <> wardah_internal.mfg_record_root_207(p_record_id) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  IF COALESCE((SELECT allocation_mode FROM wardah_internal.mfg_issue_policies_207 WHERE org_id = p_org_id), 'cumulative') <> 'explicit' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ALLOCATION_MODE_NOT_EXPLICIT';
  END IF;
  SELECT status INTO v_r.status FROM wardah_internal.mfg_production_records_206 WHERE id = p_record_id;
  IF v_r.status NOT IN ('draft','submitted') THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_ALLOCATION_RECORD_NOT_OPEN: ' || v_r.status;
  END IF;
  SELECT * INTO v_manual FROM wardah_internal.mfg_issue_movements_207 WHERE material_consumption_id = p_consumption_id AND kind = 'manual';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ISSUE_NOT_A_POSTED_MANUAL_ISSUE';
  END IF;
  SELECT product_id INTO v_product FROM wardah_internal.mfg_issue_keys_207 WHERE id = v_manual.key_id FOR UPDATE;
  IF wardah_internal.mfg_issue_record_expected_207(p_record_id, v_product) <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_ALLOCATION_COMPONENT_NOT_ON_RECORD';
  END IF;
  v_used := wardah_internal.mfg_issue_allocated_207(p_consumption_id);
  SELECT COALESCE(sum(quantity), 0) INTO v_returned FROM wardah_internal.mfg_issue_movements_207
  WHERE material_consumption_id = p_consumption_id AND kind = 'return';
  IF v_used + p_quantity + v_returned > v_manual.quantity THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_ALLOCATION_EXCEEDS_ISSUE';
  END IF;
  INSERT INTO wardah_internal.mfg_issue_allocations_207 (org_id, mo_id, key_id, material_consumption_id, root_record_id,
    quantity, created_by, idempotency_key)
  VALUES (p_org_id, v_r.mo_id, v_manual.key_id, p_consumption_id, wardah_internal.mfg_record_root_207(p_record_id),
    p_quantity, auth.uid(), p_idempotency_key)
  RETURNING id INTO v_id;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.material_issue.allocate', 'material_consumption', p_consumption_id::text,
          jsonb_build_object('allocation_id', v_id, 'record_id', p_record_id, 'quantity', p_quantity),
          jsonb_build_object('source', 'rpc_allocate_material_issue_207', 'migration', 207));
  RETURN (SELECT to_jsonb(a) - 'idempotency_key' FROM wardah_internal.mfg_issue_allocations_207 a WHERE a.id = v_id)
         || jsonb_build_object('replayed', false);
END
$fn$;

-- C5: approve (or retire, p_active = false) a substitute link with its factor, from a time on.
CREATE FUNCTION public.rpc_set_material_substitute_207(
  p_org_id uuid, p_product_id uuid, p_substitute_product_id uuid, p_factor numeric, p_effective_from timestamptz,
  p_active boolean, p_reason text, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_prev wardah_internal.mfg_material_substitutes_207;
  v_id uuid;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_issue_require_207(p_org_id, 'manufacturing.material_substitutes.approve');
  IF p_idempotency_key IS NULL OR p_active IS NULL OR p_effective_from IS NULL OR p_factor IS NULL OR p_factor <= 0
     OR length(btrim(COALESCE(p_reason, ''))) = 0 OR p_product_id IS NOT DISTINCT FROM p_substitute_product_id
     OR (SELECT count(*) FROM public.products WHERE org_id = p_org_id AND id IN (p_product_id, p_substitute_product_id)) <> 2 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_SUBSTITUTE_INVALID';
  END IF;
  SELECT * INTO v_prev FROM wardah_internal.mfg_material_substitutes_207 WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF (v_prev.product_id, v_prev.substitute_product_id, v_prev.factor, v_prev.is_active, v_prev.effective_from)
       IS DISTINCT FROM (p_product_id, p_substitute_product_id, p_factor, p_active, p_effective_from) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  INSERT INTO wardah_internal.mfg_material_substitutes_207 (org_id, product_id, substitute_product_id, factor, is_active,
    effective_from, reason, approved_by, idempotency_key)
  VALUES (p_org_id, p_product_id, p_substitute_product_id, p_factor, p_active, p_effective_from, btrim(p_reason),
    auth.uid(), p_idempotency_key)
  RETURNING id INTO v_id;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.material_substitute.set', 'mfg_material_substitute', v_id::text,
          jsonb_build_object('product_id', p_product_id, 'substitute_product_id', p_substitute_product_id,
                             'factor', p_factor, 'active', p_active, 'effective_from', p_effective_from),
          jsonb_build_object('source', 'rpc_set_material_substitute_207', 'migration', 207, 'reason', p_reason));
  RETURN (SELECT to_jsonb(s) - 'idempotency_key' FROM wardah_internal.mfg_material_substitutes_207 s WHERE s.id = v_id)
         || jsonb_build_object('replayed', false);
END
$fn$;

-- C7: add a reason to the company list. Nothing is seeded; the list is the factory's to confirm.
CREATE FUNCTION public.rpc_add_issue_variance_reason_207(p_org_id uuid, p_code text, p_kind text, p_label text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_row wardah_internal.mfg_issue_variance_reasons_207;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT COALESCE(wardah_internal.manufacturing_settings_can_update_201(p_org_id), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_ISSUE_PERMISSION_DENIED: manufacturing.settings.update';
  END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('shortage','surplus') OR length(btrim(COALESCE(p_code, ''))) = 0
     OR length(btrim(COALESCE(p_label, ''))) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_VARIANCE_REASON_INVALID';
  END IF;
  INSERT INTO wardah_internal.mfg_issue_variance_reasons_207 (org_id, code, kind, label, created_by)
  VALUES (p_org_id, btrim(p_code), p_kind, btrim(p_label), auth.uid()) RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.material_variance_reason.add', 'mfg_issue_variance_reason', v_row.id::text,
          to_jsonb(v_row), jsonb_build_object('source', 'rpc_add_issue_variance_reason_207', 'migration', 207));
  RETURN to_jsonb(v_row);
END
$fn$;

-- C7: classify the current variance of one component in a stage.
CREATE FUNCTION public.rpc_classify_issue_variance_207(
  p_org_id uuid, p_mo_id uuid, p_stage_id uuid, p_product_id uuid, p_reason_id uuid, p_note text, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_prev wardah_internal.mfg_issue_variance_classifications_207;
  v_reason wardah_internal.mfg_issue_variance_reasons_207;
  v_key uuid;
  v_expected numeric;
  v_net numeric;
  v_id uuid;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.mfg_issue_require_explicit_207(p_org_id, 'manufacturing.material_variances.classify');
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  PERFORM 1 FROM public.manufacturing_orders WHERE id = p_mo_id AND org_id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_MO_NOT_FOUND';
  END IF;
  SELECT * INTO v_prev FROM wardah_internal.mfg_issue_variance_classifications_207
  WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prev.key_id IS DISTINCT FROM wardah_internal.mfg_issue_key_id_207(p_mo_id, p_stage_id, p_product_id)
       OR v_prev.reason_id <> p_reason_id THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_ISSUE_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) - 'idempotency_key' || jsonb_build_object('replayed', true);
  END IF;
  SELECT * INTO v_reason FROM wardah_internal.mfg_issue_variance_reasons_207 WHERE id = p_reason_id AND org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_VARIANCE_REASON_NOT_FOUND';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.products WHERE id = p_product_id AND org_id = p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_VARIANCE_COMPONENT_NOT_FOUND';
  END IF;
  PERFORM wardah_internal.mfg_issue_lock_keys_207(p_org_id, p_mo_id, p_stage_id, ARRAY[p_product_id]);
  v_key := wardah_internal.mfg_issue_key_id_207(p_mo_id, p_stage_id, p_product_id);
  v_expected := round(wardah_internal.mfg_issue_expected_207(p_mo_id, p_stage_id, p_product_id), 6);
  v_net := round(wardah_internal.mfg_issue_net_207(v_key), 6);
  IF v_expected = v_net THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_VARIANCE_NONE';
  END IF;
  IF (v_net > v_expected) <> (v_reason.kind = 'surplus') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_VARIANCE_REASON_KIND_MISMATCH';
  END IF;
  INSERT INTO wardah_internal.mfg_issue_variance_classifications_207 (org_id, key_id, expected_qty, net_qty, reason_id,
    note, classified_by, idempotency_key)
  VALUES (p_org_id, v_key, v_expected, v_net, p_reason_id, NULLIF(btrim(COALESCE(p_note, '')), ''), auth.uid(), p_idempotency_key)
  RETURNING id INTO v_id;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.material_variance.classify', 'mfg_issue_key', v_key::text,
          jsonb_build_object('expected', v_expected, 'net', v_net, 'reason_id', p_reason_id),
          jsonb_build_object('source', 'rpc_classify_issue_variance_207', 'migration', 207, 'note', p_note));
  RETURN (SELECT to_jsonb(x) - 'idempotency_key' FROM wardah_internal.mfg_issue_variance_classifications_207 x WHERE x.id = v_id)
         || jsonb_build_object('replayed', false);
END
$fn$;

-- Read: policy, per-component expected/net/variance state, movements, corrections.
CREATE FUNCTION public.rpc_get_mo_material_issue_207(p_org_id uuid, p_mo_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT (COALESCE(public.has_permission(auth.uid(), p_org_id, 'manufacturing.orders.read'), false)
          OR EXISTS (SELECT 1 FROM unnest(ARRAY['manufacturing.production_records.approve','manufacturing.material_issue.return',
                       'manufacturing.material_variances.classify','manufacturing.material_consumption.consume']) k
                     WHERE COALESCE(public.has_permission(auth.uid(), p_org_id, k::character varying), false))) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_ISSUE_PERMISSION_DENIED: manufacturing.orders.read';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.manufacturing_orders WHERE id = p_mo_id AND org_id = p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_MO_NOT_FOUND';
  END IF;
  RETURN jsonb_build_object(
    'mo_id', p_mo_id,
    'policy', (SELECT to_jsonb(p) || jsonb_build_object('items',
                 COALESCE((SELECT jsonb_object_agg(i.product_id, i.mode) FROM wardah_internal.mfg_issue_policy_items_207 i
                           WHERE i.org_id = p_org_id), '{}'::jsonb))
               FROM wardah_internal.mfg_issue_policies_207 p WHERE p.org_id = p_org_id),
    'components', COALESCE((SELECT jsonb_agg(to_jsonb(v)) FROM wardah_internal.mfg_issue_variances_207(p_org_id, p_mo_id) v), '[]'::jsonb),
    'movements', COALESCE((SELECT jsonb_agg(to_jsonb(m) - 'idempotency_key' - 'stock_result' ORDER BY m.seq)
                           FROM wardah_internal.mfg_issue_movements_207 m WHERE m.mo_id = p_mo_id), '[]'::jsonb),
    'corrections', COALESCE((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.created_at)
                             FROM wardah_internal.mfg_record_corrections_207 c WHERE c.mo_id = p_mo_id), '[]'::jsonb),
    'allocation_releases', COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at, x.id)
                             FROM wardah_internal.mfg_issue_allocation_releases_207 x WHERE x.mo_id = p_mo_id), '[]'::jsonb));
END
$fn$;

DO $grants$
DECLARE
  v_sig text;
BEGIN
  FOR v_sig IN
    SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname LIKE 'rpc\_%\_207' ESCAPE '\'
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
BEGIN
  IF (SELECT count(*) FROM public.permissions
      WHERE permission_key IN ('manufacturing.material_issue.return','manufacturing.material_issue.allocate',
                               'manufacturing.material_substitutes.approve','manufacturing.material_variances.classify')) <> 4 THEN
    RAISE EXCEPTION 'M207_POSTFLIGHT_PERMISSIONS';
  END IF;
  -- ج7: classification has no admin bypass; one snapshot line per (stage, component).
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'public.rpc_classify_issue_variance_207(uuid,uuid,uuid,uuid,uuid,text,uuid)'::regprocedure)
       NOT LIKE '%mfg_issue_require_explicit_207(p_org_id, ''manufacturing.material_variances.classify'')%'
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'zz_mfg_issue_snapshot_unique_component_207'
                    AND tgrelid = 'wardah_internal.mo_bom_snapshots_206'::regclass AND tgenabled = 'O') THEN
    RAISE EXCEPTION 'M207_POSTFLIGHT_C7_OR_SNAPSHOT_GUARD';
  END IF;
  FOR v_sig IN
    SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'wardah_internal' AND p.proname LIKE '%\_207' ESCAPE '\'
  LOOP
    IF has_function_privilege('authenticated', v_sig, 'EXECUTE') OR has_function_privilege('anon', v_sig, 'EXECUTE')
       OR has_function_privilege('service_role', v_sig, 'EXECUTE')
       OR (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure) THEN
      RAISE EXCEPTION 'M207_POSTFLIGHT_INTERNAL_EXPOSED: %', v_sig;
    END IF;
  END LOOP;
  FOR v_sig IN
    SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname LIKE 'rpc\_%\_207' ESCAPE '\'
  LOOP
    IF NOT has_function_privilege('authenticated', v_sig, 'EXECUTE') OR has_function_privilege('anon', v_sig, 'EXECUTE')
       OR has_function_privilege('service_role', v_sig, 'EXECUTE')
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_sig::regprocedure) THEN
      RAISE EXCEPTION 'M207_POSTFLIGHT_RPC_ACL: %', v_sig;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname LIKE 'rpc\_%\_207' ESCAPE '\') <> 8 THEN
    RAISE EXCEPTION 'M207_POSTFLIGHT_RPC_COUNT';
  END IF;
  -- The replaced 206 transition keeps its grant and calls the backflush.
  IF NOT has_function_privilege('authenticated', 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)', 'EXECUTE')
     OR (SELECT prosrc FROM pg_proc WHERE oid = 'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'::regprocedure)
        NOT LIKE '%mfg_backflush_on_approve_207%' THEN
    RAISE EXCEPTION 'M207_POSTFLIGHT_TRANSITION';
  END IF;
  -- Codex P1: every posted manual issue with a stage, product and warehouse is in the ledger exactly once,
  -- and nothing else was carried.
  IF EXISTS (SELECT 1 FROM public.material_consumption c
             WHERE c.consumption_type = 'MANUAL' AND c.status = 'POSTED' AND c.stage_id IS NOT NULL
               AND c.product_id IS NOT NULL AND c.warehouse_id IS NOT NULL AND c.consumed_quantity > 0
               AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m
                               WHERE m.material_consumption_id = c.id AND m.kind = 'manual'
                                 AND m.quantity = c.consumed_quantity AND m.stage_id = c.stage_id))
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m
                JOIN public.material_consumption c ON c.id = m.material_consumption_id
                WHERE c.consumption_type <> 'MANUAL' OR c.status <> 'POSTED')
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 WHERE kind <> 'manual') THEN
    RAISE EXCEPTION 'M207_POSTFLIGHT_BACKFILL';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_variance_reasons_207)
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_policies_207) THEN
    RAISE EXCEPTION 'M207_POSTFLIGHT_SEEDED';  -- C7 and X3: nothing assumed
  END IF;
END
$postflight$;
