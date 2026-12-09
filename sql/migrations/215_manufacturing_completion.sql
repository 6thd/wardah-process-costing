-- 215: Manufacturing accounting completion (#230): stage cost postings, finished-goods receipt with the triple quantity
-- match, the single path to `done`, per-stage WIP reconciliation.
--
-- Decisions: the Group E + #230 decision paper (docs/db/GROUP_E_230_DECISION_PAPER.md, K1-K8) and the approved M215 design
-- docs/db/MANUFACTURING_COMPLETION_215_DESIGN.md (owner final approval 2026-12-07 at 58f8a33: s1-s8, review notes n1-n5,
-- reviews 2-4). Runbook: docs/db/MANUFACTURING_COMPLETION_215_RUNBOOK.md. Reference model:
-- docs/db/manufacturing-completion-215/reference_215.py.
--
-- After 215:
--   1. Posting unit = one approved 209 calculation whose sources are posted (s1): rpc_post_stage_cost_215, and the batch
--      rpc_post_mo_period_215 (every approved calculation of an order and period, in stage order, all or nothing). The
--      14 gates of design §4.1 run before any write; the explicit grant manufacturing.costing.post (no Org Admin / Super
--      Admin bypass, outside template wildcard expansion); the poster is not the drafter (R4).
--   2. One non-inventory entry per calculation (labor and overhead absorption, abnormal loss, approved period variance),
--      dated at the costing period end or the first open period after it (K2); one FG receipt entry dated by its SLE row
--      (the local posting day, s2). No rounding line (P2): a gap is refused MFG_POSTING_ROUNDING_UNEXPECTED. Each entry is
--      registered in inventory_gl_system_entries_214 with a 215 source (the CHECK is widened; design §4.14).
--   3. FG receipt (K5, K7; design §4.3 and §4.3.1): on_period_costing (in the posting of the last stage) or on_completion
--      (in the completion); one receipt document per receipt and exactly one SLE row linked to it; approved units read
--      from the source calculations; the document's own SLE pending row consumed and nothing else.
--   4. The single path to `done`: rpc_complete_manufacturing_order_215 (orders.complete; plus the explicit costing.post
--      when it writes a receipt, s3). Row guard (BEFORE, ENABLE ALWAYS, row markers bound to the transaction and the
--      order) and a deferred commit check; done orders are frozen; no reopen in 215 (s5).
--   5. stage_costs: one immutable incremental row per posted calculation (K8); client writes closed (s6); the historical
--      rows stay as they are.
--   6. Per-stage WIP subledger (n1): wardah_internal.mfg_wip_stage_ledger_215; at the end of every posting and completion
--      the subledger of each stage of the order equals the engine (MFG_WIP_STAGE_RECON_MISMATCH) and the WIP control
--      account equals the subledger of every order (MFG_WIP_RECON_UNEXPLAINED). The WIP section of
--      inventory_gl_recon_p2_214 is replaced by the same identity (the rest of its body is unchanged).
--   7. Late cost effects on done orders (213 M6) are settled as an approved period variance (s4, cost only); quantity
--      effects are refused MFG_LATE_QUANTITY_ON_DONE_ORDER and stay open (n5).
--   8. Idempotency keys bound to (organization, operation, target, actor), read after authority (n2).
--
-- Replaced or widened (each pinned; textual edits keep owner, ACL, SECURITY DEFINER and search_path):
--   public.create_role_from_template(uuid,uuid,character varying,uuid)  manufacturing.costing.post out of wildcard
--   wardah_internal.inventory_gl_recon_p2_214(uuid,date)                 WIP section only (design §4.14 item 5)
--   CHECK inventory_gl_system_entries_214_source_check                   + mfg_stage_posting, mfg_fg_receipt
--   UNIQUE stage_costs (org_id, manufacturing_order_id, stage_number)     kept for the historical rows only (calc_id IS
--                                                                        NULL, partial unique index); rows of 215 are one
--                                                                        per calculation (design §4.8; runbook §4)
-- Pinned and unchanged: rpc_subledger_gl_reconciliation, rpc_create_journal_entry, the 214 control-account guard and
-- inventory_gl_is_control_account_214, the 213 closed-effect guard (215 uses the role and setting it reserved).
-- No data change: no existing row is rewritten; no backfill. No financial activation: nothing posts before the 214
-- cutover of an organization (MFG_POSTING_REQUIRES_INVENTORY_CUTOVER), and the cutover itself stays refused until t10-b.
-- Transaction: runner-owned; apply with psql --single-transaction.
SET LOCAL lock_timeout = '10s';

DO $preflight$
DECLARE
  v_pin record;
BEGIN
  IF to_regclass('wardah_internal.mfg_stage_cost_postings_215') IS NOT NULL
     OR to_regprocedure('public.rpc_post_stage_cost_215(uuid,uuid,text,numeric)') IS NOT NULL
     OR EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'wardah_mfg_completion_215') THEN
    RAISE EXCEPTION 'M215_ALREADY_APPLIED';
  END IF;
  IF to_regclass('wardah_internal.inventory_gl_system_entries_214') IS NULL
     OR to_regprocedure('wardah_internal.inventory_gl_writer_begin_214(uuid,date,boolean)') IS NULL
     OR to_regclass('wardah_internal.mfg_closed_order_late_effects_213') IS NULL
     OR to_regclass('wardah_internal.mfg_stage_cost_calcs_209') IS NULL THEN
    RAISE EXCEPTION 'M215_REQUIRES_214';
  END IF;
  FOR v_pin IN SELECT * FROM (VALUES
    ('public.create_role_from_template(uuid,uuid,character varying,uuid)', 'df0a7be0f95d8de4fe27cabb32358d3d', 'TEMPLATE'),
    ('wardah_internal.inventory_gl_recon_p2_214(uuid,date)', 'a9377a22c8958d3f1858518020526b2a', 'RECON_P2'),
    ('public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])', '5427c7dd98eb324d6c33f2420b6f1680', 'RECONCILIATION'),
    ('wardah_internal.mfg_closed_effect_guard_213()', 'f53d8ef7bd4e5ed015bcd614ac22180b', 'CLOSED_EFFECT_GUARD'),
    ('wardah_internal.inventory_gl_control_account_guard_214()', '6d0db63518019e81b897a393c7f8bc19', 'CONTROL_GUARD'),
    ('wardah_internal.inventory_gl_is_control_account_214(uuid,uuid)', 'b6034bb006c001d18f94a585f0770c0f', 'IS_CONTROL'),
    ('public.rpc_create_journal_entry(jsonb)', 'e7b43a41768475b457580a216cd18ea7', 'CREATE_JOURNAL_ENTRY'),
    ('public.normalize_mo_status(text)', '3b1837fcdcdeffaf20068fec79353ffa', 'NORMALIZE_MO_STATUS'),
    -- owner review 6: the 205 draft creation whose replay comparison 215 replaces
    ('public.rpc_create_mfg_cost_policy_draft_205(uuid,jsonb,integer,uuid)', '1a800462b768e47eaa24bb785ea891e2', 'CREATE_COST_POLICY_DRAFT')
  ) p(sig, md5, tag) LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_pin.sig)) IS DISTINCT FROM v_pin.md5 THEN
      RAISE EXCEPTION 'M215_FROZEN_%_DRIFT', v_pin.tag;
    END IF;
  END LOOP;
  IF (SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = 'wardah_internal.inventory_gl_system_entries_214'::regclass
        AND conname = 'inventory_gl_system_entries_214_source_check')
     IS DISTINCT FROM 'CHECK ((source = ANY (ARRAY[''material_issue''::text, ''warehouse_remap''::text, ''inventory_cutover''::text])))' THEN
    RAISE EXCEPTION 'M215_FROZEN_SYSTEM_ENTRY_SOURCE_CHECK_DRIFT';
  END IF;
  IF (SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = 'public.stage_costs'::regclass
        AND conname = 'stage_costs_org_id_manufacturing_order_id_stage_number_key')
     IS DISTINCT FROM 'UNIQUE (org_id, manufacturing_order_id, stage_number)' THEN
    RAISE EXCEPTION 'M215_FROZEN_STAGE_COSTS_UNIQUE_DRIFT';
  END IF;
  -- Review 5: the legacy stage_costs writer that 215 retires, at its 120 body.
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.upsert_stage_cost_core(uuid,uuid,integer,uuid,numeric,numeric,text,numeric,numeric,numeric,text,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric)'))
     IS DISTINCT FROM 'c3db48c8e2cb7dde1260989f8cb53d50' THEN
    RAISE EXCEPTION 'M215_FROZEN_UPSERT_STAGE_COST_CORE_DRIFT';
  END IF;
  IF EXISTS (SELECT 1 FROM public.permissions
             WHERE permission_key IN ('manufacturing.costing.post', 'manufacturing.orders.complete')) THEN
    RAISE EXCEPTION 'M215_PERMISSION_KEYS_UNEXPECTED';
  END IF;
  IF EXISTS (SELECT 1 FROM public.stock_ledger_entries WHERE voucher_type = 'Manufacturing FG Receipt 215') THEN
    RAISE EXCEPTION 'M215_RECEIPT_VOUCHER_TYPE_IN_USE';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns
             WHERE table_schema = 'public' AND table_name = 'manufacturing_orders' AND column_name = 'fg_warehouse_id') THEN
    RAISE EXCEPTION 'M215_FG_WAREHOUSE_COLUMN_UNEXPECTED';
  END IF;
END
$preflight$;

-- Session-local edit helper (pg_temp; nothing persists). The 214 pattern: each anchor must occur exactly the expected
-- number of times in the pinned body; the function is re-created from its own pg_get_functiondef.
CREATE FUNCTION pg_temp.m215_edit(p_sig text, p_tag text, p_old text[], p_new text[])
RETURNS void
LANGUAGE plpgsql
AS $fn$
DECLARE
  v_src text;
  v_def text;
  v_new text;
  v_n int;
BEGIN
  SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(p_sig);
  IF v_src IS NULL OR cardinality(p_old) <> cardinality(p_new) THEN
    RAISE EXCEPTION 'M215_EDIT_%_MISSING', p_tag;
  END IF;
  v_new := v_src;
  FOR i IN 1 .. cardinality(p_old) LOOP
    v_n := (length(v_new) - length(replace(v_new, p_old[i], ''))) / length(p_old[i]);
    IF v_n <> 1 THEN
      RAISE EXCEPTION 'M215_EDIT_%_ANCHOR_% (found % times)', p_tag, i, v_n;
    END IF;
    v_new := replace(v_new, p_old[i], p_new[i]);
  END LOOP;
  IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M215_EDIT_%_DEFINITION_UNEXPECTED', p_tag;
  END IF;
  EXECUTE replace(v_def, v_src, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(p_sig)) IS DISTINCT FROM v_new THEN
    RAISE EXCEPTION 'M215_EDIT_%_NOT_WRITTEN', p_tag;
  END IF;
END
$fn$;

-- ---------------------------------------------------------------------------
-- 1. Permission catalog (design §4.12): costing.post is explicit only and leaves template wildcard expansion;
--    orders.complete is an ordinary key.
-- ---------------------------------------------------------------------------
INSERT INTO public.permissions(module_id,resource,resource_ar,action,action_ar,
  permission_key,description,description_ar)
SELECT m.id,v.resource,v.resource_ar,v.action,v.action_ar,v.key,v.description,v.description_ar
FROM public.modules m JOIN (VALUES
  ('manufacturing','costing','تكاليف المراحل','post','ترحيل',
   'manufacturing.costing.post',
   'Post approved stage cost calculations and finished-goods receipts to the ledger (explicit grant only)',
   'ترحيل حسابات تكلفة المراحل المعتمدة واستلام الإنتاج التام إلى الأستاذ (منح صريح فقط)'),
  ('manufacturing','orders','أوامر التصنيع','complete','إكمال',
   'manufacturing.orders.complete',
   'Complete a manufacturing order (the single path to done)',
   'إكمال أمر التصنيع (المسار الوحيد إلى الحالة المنتهية)')
) v(module,resource,resource_ar,action,action_ar,key,description,description_ar) ON m.name = v.module;
DO $keys$
BEGIN
  IF (SELECT count(*) FROM public.permissions
      WHERE permission_key IN ('manufacturing.costing.post', 'manufacturing.orders.complete')) <> 2 THEN
    RAISE EXCEPTION 'M215_PERMISSION_KEYS_NOT_WRITTEN';
  END IF;
END
$keys$;

SELECT pg_temp.m215_edit(
  'public.create_role_from_template(uuid,uuid,character varying,uuid)', 'TEMPLATE',
  ARRAY[E'''accounting.rounding_year.reopen'')',
        E'-- Preserve the M175 audit record; M196, M199, M201, M205, M207, M209,\n    -- M210, M213 and M214 only narrow template expansion above.'],
  ARRAY[E'''accounting.rounding_year.reopen'',\n                 ''manufacturing.costing.post'')',
        E'-- Preserve the M175 audit record; M196, M199, M201, M205, M207, M209,\n    -- M210, M213, M214 and M215 only narrow template expansion above.']);

-- ---------------------------------------------------------------------------
-- 2. The settlement role reserved by 213 (mfg_closed_effect_guard_213: current_user = wardah_mfg_completion_215 and
--    the transaction setting naming the row). NOLOGIN, no attributes; it owns exactly one function (section 6).
-- ---------------------------------------------------------------------------
CREATE ROLE wardah_mfg_completion_215 NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT;

-- ---------------------------------------------------------------------------
-- 3. Tables (design §5). All in wardah_internal; no client privileges; append-only except the markers.
-- ---------------------------------------------------------------------------
-- The WIP account of the organization at its first 215 posting (§4.14 item 7). One row, never changed.
CREATE TABLE wardah_internal.mfg_wip_account_pin_215 (
  org_id uuid PRIMARY KEY REFERENCES public.organizations(id),
  account_id uuid NOT NULL REFERENCES public.gl_accounts(id),
  pinned_by uuid,
  pinned_at timestamptz NOT NULL DEFAULT now()
);

-- Idempotency (§4.13): unique on (org, key); bound to operation, target and actor; written only by a successful call.
CREATE TABLE wardah_internal.mfg_idempotency_keys_215 (
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  idempotency_key text NOT NULL,
  operation text NOT NULL CHECK (operation IN ('post_calc', 'post_mo_period', 'complete')),
  target_id uuid NOT NULL,
  actor uuid NOT NULL,
  payload_fp text NOT NULL,
  required_keys jsonb NOT NULL,
  result jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, idempotency_key)
);

-- One row per posted calculation (§4.2).
CREATE TABLE wardah_internal.mfg_stage_cost_postings_215 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id),
  stage_id uuid NOT NULL REFERENCES public.manufacturing_stages(id),
  period_start date NOT NULL,
  calc_id uuid NOT NULL UNIQUE REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id),
  is_last_stage boolean NOT NULL,
  units_completed numeric NOT NULL,
  output_cents bigint NOT NULL,
  entry_id uuid REFERENCES public.gl_entries(id) DEFERRABLE INITIALLY DEFERRED,
  entry_date date NOT NULL,
  receipt_id uuid,
  settled_effect_ids uuid[] NOT NULL DEFAULT '{}',
  posted_by uuid NOT NULL,
  posted_at timestamptz NOT NULL DEFAULT now(),
  xact xid8 NOT NULL DEFAULT pg_catalog.pg_current_xact_id()
);
CREATE INDEX mfg_stage_cost_postings_215_mo ON wardah_internal.mfg_stage_cost_postings_215 (mo_id, stage_id, period_start);

-- FG receipt documents (§4.3, §4.3.1). One SLE row per document (unique sle_id; partial unique index on the SLE side).
CREATE TABLE wardah_internal.mfg_fg_receipts_215 (
  id uuid PRIMARY KEY,
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id),
  kind text NOT NULL CHECK (kind IN ('period_costing', 'completion')),
  source_calc_ids uuid[] NOT NULL CHECK (cardinality(source_calc_ids) > 0),
  units numeric NOT NULL CHECK (units > 0),
  amount_cents bigint NOT NULL CHECK (amount_cents > 0),
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id),
  product_id uuid NOT NULL,
  sle_id uuid NOT NULL,
  journal_id uuid NOT NULL REFERENCES public.gl_entries(id) DEFERRABLE INITIALLY DEFERRED,
  posted_on date NOT NULL,
  idempotency_key text NOT NULL,
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  xact xid8 NOT NULL DEFAULT pg_catalog.pg_current_xact_id(),
  UNIQUE (org_id, idempotency_key)
);
CREATE UNIQUE INDEX mfg_fg_receipts_215_sle ON wardah_internal.mfg_fg_receipts_215 (sle_id);
CREATE INDEX mfg_fg_receipts_215_mo ON wardah_internal.mfg_fg_receipts_215 (mo_id);
-- Each source calculation in one receipt only (the design's received_by_receipt_id, kept append-only as its own table).
CREATE TABLE wardah_internal.mfg_fg_receipt_sources_215 (
  calc_id uuid PRIMARY KEY REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id),
  receipt_id uuid NOT NULL REFERENCES wardah_internal.mfg_fg_receipts_215(id),
  org_id uuid NOT NULL
);

-- FG receipt policy (K5-3): rules inside a cost policy version; one pin per order.
CREATE TABLE wardah_internal.mfg_fg_receipt_rules_215 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  policy_version_id uuid NOT NULL REFERENCES wardah_internal.mfg_cost_policy_versions(id),
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  level text NOT NULL CHECK (level IN ('item', 'item_category', 'company')),
  ref_id uuid,
  option text NOT NULL CHECK (option IN ('on_completion', 'on_period_costing', 'immediate_provisional')),
  sources text[] NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((level = 'company') = (ref_id IS NULL)),
  CHECK (option = 'immediate_provisional' OR cardinality(sources) = 0)
);
CREATE UNIQUE INDEX mfg_fg_receipt_rules_215_key
  ON wardah_internal.mfg_fg_receipt_rules_215 (policy_version_id, level, COALESCE(ref_id, '00000000-0000-0000-0000-000000000000'::uuid));
-- The rules a pending 205 draft carries; copied into the version by the 205 approval itself (a trigger on the version
-- insert), so approval stays the one 205 path. Attached once per draft.
CREATE TABLE wardah_internal.mfg_fg_receipt_draft_rules_215 (
  draft_id uuid PRIMARY KEY REFERENCES wardah_internal.mfg_cost_policy_drafts_205(id),
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  rules jsonb NOT NULL,
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
-- Review 5, P2: the cost policy versions that exist when 215 is applied. Only these may stay without FG receipt rules
-- (their orders take the late pin); every version created later carries a company rule, or its approval is refused.
-- Filled once below; no row is added, changed or removed afterwards.
CREATE TABLE wardah_internal.mfg_fg_historical_versions_215 (
  policy_version_id uuid PRIMARY KEY REFERENCES wardah_internal.mfg_cost_policy_versions(id),
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  recorded_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO wardah_internal.mfg_fg_historical_versions_215 (policy_version_id, org_id)
SELECT v.id, v.org_id FROM wardah_internal.mfg_cost_policy_versions v;
CREATE TABLE wardah_internal.mo_fg_receipt_pins_215 (
  mo_id uuid PRIMARY KEY REFERENCES public.manufacturing_orders(id),
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  option text NOT NULL CHECK (option IN ('on_completion', 'on_period_costing', 'immediate_provisional')),
  sources text[] NOT NULL DEFAULT '{}',
  policy_version_id uuid REFERENCES wardah_internal.mfg_cost_policy_versions(id),
  rule_id uuid REFERENCES wardah_internal.mfg_fg_receipt_rules_215(id),
  pin_source text NOT NULL CHECK (pin_source IN ('pin_event', 'late_pin')),
  pinned_on date NOT NULL,
  pinned_by uuid,
  reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (pin_source = 'pin_event' OR (pinned_by IS NOT NULL AND reason IS NOT NULL))
);

-- Completion events (§4.7): one per order.
CREATE TABLE wardah_internal.mfg_completions_215 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  mo_id uuid NOT NULL UNIQUE REFERENCES public.manufacturing_orders(id),
  idempotency_key text NOT NULL,
  receipt_id uuid REFERENCES wardah_internal.mfg_fg_receipts_215(id),
  completed_quantity numeric NOT NULL,
  scrap_quantity numeric NOT NULL,
  total_cost numeric NOT NULL,
  unit_cost numeric NOT NULL,
  completed_date date NOT NULL,
  completed_by uuid NOT NULL,
  xact xid8 NOT NULL DEFAULT pg_catalog.pg_current_xact_id(),
  created_at timestamptz NOT NULL DEFAULT now()
);

-- Per-stage WIP subledger (§4.10a): one row per WIP line 215 writes, with its stage; transfers as two rows with no entry,
-- written when the RECEIVING calculation is posted. amount_cents is the signed effect on WIP.
CREATE TABLE wardah_internal.mfg_wip_stage_ledger_215 (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  mo_id uuid NOT NULL REFERENCES public.manufacturing_orders(id),
  stage_id uuid NOT NULL REFERENCES public.manufacturing_stages(id),
  kind text NOT NULL CHECK (kind IN ('labor', 'overhead', 'abnormal', 'period_variance', 'fg_receipt',
                                     'transfer_in', 'transfer_out')),
  amount_cents bigint NOT NULL,
  calc_id uuid REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id),
  posting_id uuid REFERENCES wardah_internal.mfg_stage_cost_postings_215(id),
  receipt_id uuid REFERENCES wardah_internal.mfg_fg_receipts_215(id),
  entry_id uuid REFERENCES public.gl_entries(id) DEFERRABLE INITIALLY DEFERRED,
  entry_date date NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((kind IN ('transfer_in', 'transfer_out')) = (entry_id IS NULL))
);
CREATE INDEX mfg_wip_stage_ledger_215_mo ON wardah_internal.mfg_wip_stage_ledger_215 (org_id, mo_id, stage_id);

-- Transaction markers of the completion (§4.7.1): rows, not settings; written and removed by the completion RPC only.
CREATE TABLE wardah_internal.mfg_completion_txn_markers_215 (
  xact xid8 NOT NULL DEFAULT pg_catalog.pg_current_xact_id(),
  mo_id uuid NOT NULL,
  PRIMARY KEY (xact, mo_id)
);

REVOKE ALL ON wardah_internal.mfg_wip_account_pin_215, wardah_internal.mfg_idempotency_keys_215,
  wardah_internal.mfg_stage_cost_postings_215, wardah_internal.mfg_fg_receipts_215, wardah_internal.mfg_fg_receipt_sources_215,
  wardah_internal.mfg_fg_receipt_rules_215, wardah_internal.mfg_fg_receipt_draft_rules_215, wardah_internal.mo_fg_receipt_pins_215,
  wardah_internal.mfg_completions_215, wardah_internal.mfg_wip_stage_ledger_215, wardah_internal.mfg_completion_txn_markers_215,
  wardah_internal.mfg_fg_historical_versions_215
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION wardah_internal.mfg_append_only_215()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $fn$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_215_HISTORY_IMMUTABLE: ' || TG_TABLE_NAME;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_append_only_215() FROM PUBLIC, anon, authenticated, service_role;
DO $append_only$
DECLARE
  v_t text;
BEGIN
  FOREACH v_t IN ARRAY ARRAY['mfg_wip_account_pin_215', 'mfg_idempotency_keys_215', 'mfg_stage_cost_postings_215',
                             'mfg_fg_receipts_215', 'mfg_fg_receipt_sources_215', 'mfg_fg_receipt_rules_215',
                             'mfg_fg_receipt_draft_rules_215', 'mo_fg_receipt_pins_215', 'mfg_completions_215',
                             'mfg_wip_stage_ledger_215', 'mfg_fg_historical_versions_215'] LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE OR DELETE ON wardah_internal.%I FOR EACH ROW '
                   'EXECUTE FUNCTION wardah_internal.mfg_append_only_215()', v_t || '_immutable', v_t);
    EXECUTE format('CREATE TRIGGER %I BEFORE TRUNCATE ON wardah_internal.%I FOR EACH STATEMENT '
                   'EXECUTE FUNCTION wardah_internal.mfg_append_only_215()', v_t || '_no_truncate', v_t);
    EXECUTE format('ALTER TABLE wardah_internal.%I ENABLE ALWAYS TRIGGER %I', v_t, v_t || '_immutable');
    EXECUTE format('ALTER TABLE wardah_internal.%I ENABLE ALWAYS TRIGGER %I', v_t, v_t || '_no_truncate');
  END LOOP;
END
$append_only$;
-- The historical set is closed: no version joins it after 215.
CREATE TRIGGER mfg_fg_historical_versions_215_no_insert BEFORE INSERT ON wardah_internal.mfg_fg_historical_versions_215
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_append_only_215();
ALTER TABLE wardah_internal.mfg_fg_historical_versions_215 ENABLE ALWAYS TRIGGER mfg_fg_historical_versions_215_no_insert;

-- ---------------------------------------------------------------------------
-- 4. Columns (additive) and the 215 SLE receipt type.
-- ---------------------------------------------------------------------------
ALTER TABLE public.manufacturing_orders
  ADD COLUMN fg_warehouse_id uuid REFERENCES public.warehouses(id);

ALTER TABLE public.stage_costs
  ADD COLUMN stage_id uuid REFERENCES public.manufacturing_stages(id),
  ADD COLUMN period_start date,
  ADD COLUMN calc_id uuid REFERENCES wardah_internal.mfg_stage_cost_calcs_209(id),
  ADD COLUMN posting_id uuid REFERENCES wardah_internal.mfg_stage_cost_postings_215(id),
  ADD COLUMN incremental_cost numeric(18,2),
  ADD COLUMN abnormal_cost numeric(18,2),
  ADD COLUMN period_variance_cost numeric(18,2),
  ADD COLUMN ending_wip_cost numeric(18,2),
  ADD COLUMN transferred_out_cost numeric(18,2);
CREATE UNIQUE INDEX stage_costs_calc_215 ON public.stage_costs (calc_id) WHERE calc_id IS NOT NULL;
-- K8: one row per posted calculation, so several rows per (order, stage). The historical unique rule is kept exactly for
-- the rows it was written for (calc_id IS NULL) as a partial unique index; the constraint itself is replaced by it.
CREATE UNIQUE INDEX stage_costs_legacy_stage_215 ON public.stage_costs (org_id, manufacturing_order_id, stage_number)
  WHERE calc_id IS NULL;
ALTER TABLE public.stage_costs DROP CONSTRAINT stage_costs_org_id_manufacturing_order_id_stage_number_key;

-- Review 5 (owner decision on upsert_stage_cost_core): the legacy stage_costs writer is retired with a named refusal.
-- Its consumers: the 120 wrapper public.upsert_stage_cost (EXECUTE to authenticated; it checks membership, then calls
-- this core, so it now refuses too) and nothing else in the database; in the client, process-costing-service throws
-- StageCostingUnavailableError before any call, and the repository's direct stage_costs upsert is closed by the 215
-- client-write closure. Without this body the core would fail on the dropped constraint (42P10, ON CONFLICT with no
-- matching unique rule) — an accident, not a decision. Same signature, result and ACL (postgres, service_role); SECURITY
-- INVOKER now (it reads and writes nothing); the
-- stage_costs rows it wrote stay as they are.
CREATE OR REPLACE FUNCTION public.upsert_stage_cost_core(p_tenant uuid, p_mo uuid, p_stage integer, p_wc uuid,
  p_good_qty numeric, p_dm numeric DEFAULT 0, p_mode text DEFAULT 'precosted'::text, p_scrap_qty numeric DEFAULT 0,
  p_rework_qty numeric DEFAULT 0, p_input_qty numeric DEFAULT NULL::numeric, p_notes text DEFAULT NULL::text,
  p_wip_end_qty numeric DEFAULT 0, p_wip_end_dm_completion_pct numeric DEFAULT 0, p_wip_end_cc_completion_pct numeric DEFAULT 0,
  p_regrind_cost numeric DEFAULT 0, p_waste_credit numeric DEFAULT 0, p_wip_beginning_qty numeric DEFAULT 0,
  p_wip_beginning_dm_completion_pct numeric DEFAULT 0, p_wip_beginning_cc_completion_pct numeric DEFAULT 0,
  p_wip_beginning_cost numeric DEFAULT 0)
RETURNS TABLE(stage_id uuid, total_cost numeric, unit_cost numeric, transferred_in numeric, labor_cost numeric,
              overhead_cost numeric, eup numeric, normal_scrap_cost numeric, abnormal_scrap_cost numeric, costing_method text,
              wip_beginning_cost numeric, current_period_cost numeric)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $fn$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = 'STAGE_COSTS_LEGACY_UPSERT_RETIRED_215',
    HINT = 'stage_costs rows are written by rpc_post_stage_cost_215 from approved 209 calculations';
END
$fn$;
REVOKE ALL ON FUNCTION public.upsert_stage_cost_core(uuid,uuid,integer,uuid,numeric,numeric,text,numeric,numeric,numeric,text,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric,numeric) FROM PUBLIC, anon, authenticated;

-- §4.3.1 3a: one SLE row per receipt document (a new voucher type; no existing row carries it).
CREATE UNIQUE INDEX stock_ledger_entries_fg_receipt_215 ON public.stock_ledger_entries (voucher_type, voucher_id)
  WHERE voucher_type = 'Manufacturing FG Receipt 215';

-- §4.14 item 1: the registry accepts the two 215 sources (the 214 text was pinned in the preflight).
ALTER TABLE wardah_internal.inventory_gl_system_entries_214
  DROP CONSTRAINT inventory_gl_system_entries_214_source_check,
  ADD CONSTRAINT inventory_gl_system_entries_214_source_check CHECK (source IN ('material_issue', 'warehouse_remap',
    'inventory_cutover', 'mfg_stage_posting', 'mfg_fg_receipt'));

-- ---------------------------------------------------------------------------
-- 5. Internal helpers (no client grants).
-- ---------------------------------------------------------------------------
-- The stages of an order in stage order: its approved snapshot operations, its WIP logs and its calculations.
CREATE FUNCTION wardah_internal.mfg_mo_stages_215(p_mo uuid)
RETURNS TABLE(stage_id uuid, seq integer, is_last boolean)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  WITH s AS (
    SELECT st.id, st.order_sequence FROM public.manufacturing_stages st
    WHERE st.id IN (SELECT o.stage_id FROM wardah_internal.mo_bom_snapshot_operations_206 o
                    JOIN wardah_internal.mo_bom_snapshots_206 n ON n.id = o.snapshot_id
                    WHERE n.mo_id = p_mo AND n.status = 'approved' AND o.stage_id IS NOT NULL
                    UNION SELECT w.stage_id FROM public.stage_wip_log w WHERE w.mo_id = p_mo AND w.stage_id IS NOT NULL
                    UNION SELECT c.stage_id FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.mo_id = p_mo)
  )
  SELECT s.id, s.order_sequence, s.id = (SELECT s2.id FROM s s2 ORDER BY s2.order_sequence DESC, s2.id DESC LIMIT 1)
  FROM s ORDER BY s.order_sequence, s.id
$fn$;

CREATE FUNCTION wardah_internal.mfg_mo_last_stage_215(p_mo uuid)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT x.stage_id FROM wardah_internal.mfg_mo_stages_215(p_mo) x WHERE x.is_last
$fn$;

-- §4.9: the kind of a 213 late effect, from the entry it records (never written on the append-only 213 row).
CREATE FUNCTION wardah_internal.mfg_late_effect_kind_215(p_entry_kind text, p_entry_id uuid)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT CASE WHEN p_entry_kind = 'production_input'
                   AND (SELECT i.input_kind FROM wardah_internal.mfg_production_inputs_206 i WHERE i.id = p_entry_id)
                       IN ('labor_hours', 'machine_hours')
              THEN 'cost' ELSE 'quantity' END
$fn$;

-- Explicit grant through an active, unexpired role that names the key (no Org Admin / Super Admin bypass).
CREATE FUNCTION wardah_internal.mfg_has_explicit_215(p_org uuid, p_key text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.user_roles ur
    JOIN public.roles r ON r.id = ur.role_id AND r.org_id = ur.org_id AND r.is_active IS TRUE
    JOIN public.role_permissions rp ON rp.role_id = r.id
    JOIN public.permissions p ON p.id = rp.permission_id
    JOIN public.user_organizations uo ON uo.user_id = ur.user_id AND uo.org_id = ur.org_id AND uo.is_active IS TRUE
    WHERE ur.user_id = auth.uid() AND ur.org_id = p_org AND p.permission_key = p_key
      AND (ur.expires_at IS NULL OR ur.expires_at > clock_timestamp()))
$fn$;

-- §4.6: the account of an event for a work center (its own row, else the general row); NULL when none.
CREATE FUNCTION wardah_internal.mfg_event_account_215(p_org uuid, p_event text, p_work_center uuid, p_side text)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT a.id FROM public.gl_event_mappings m
  JOIN public.gl_accounts a ON a.org_id = m.org_id
   AND a.code = CASE WHEN p_side = 'debit' THEN m.debit_account_code ELSE m.credit_account_code END
  WHERE m.org_id = p_org AND m.event_code = p_event AND m.is_active IS TRUE
    AND (m.work_center_code IS NULL
         OR m.work_center_code = (SELECT w.code FROM public.work_centers w WHERE w.id = p_work_center AND w.org_id = p_org))
  ORDER BY m.work_center_code IS NULL, m.id
  LIMIT 1
$fn$;

-- §4.6: blockers of the mappings (sorted codes; empty = none). p_needs NULL = the readiness view (everything); otherwise
-- {abnormal, variance} say whether this posting has an abnormal loss or a period variance. One WIP control (K4): every
-- active absorption row debits the MATERIAL_ISSUE debit account, every relief row credits it.
CREATE FUNCTION wardah_internal.mfg_posting_mapping_check_215(p_org uuid, p_needs jsonb)
RETURNS text[]
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_wip text;
  v_out text[] := '{}';
  v_div text[];
  v_all boolean := p_needs IS NULL;
BEGIN
  SELECT m.debit_account_code INTO v_wip FROM public.gl_event_mappings m
  WHERE m.org_id = p_org AND m.event_code = 'MATERIAL_ISSUE' AND m.work_center_code IS NULL AND m.is_active IS TRUE
  ORDER BY m.id LIMIT 1;
  IF v_wip IS NULL OR NOT EXISTS (SELECT 1 FROM public.gl_accounts a WHERE a.org_id = p_org AND a.code = v_wip) THEN
    RETURN ARRAY['MATERIAL_ISSUE_MAPPING_MISSING'];
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.gl_event_mappings m WHERE m.org_id = p_org AND m.event_code = 'LABOR_APPLIED'
                 AND m.work_center_code IS NULL AND m.is_active IS TRUE) THEN
    v_out := v_out || 'LABOR_APPLIED_MAPPING_MISSING'::text;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.gl_event_mappings m WHERE m.org_id = p_org AND m.event_code = 'OH_APPLIED'
                 AND m.work_center_code IS NULL AND m.is_active IS TRUE) THEN
    v_out := v_out || 'OH_APPLIED_MAPPING_MISSING'::text;
  END IF;
  IF (v_all OR COALESCE((p_needs->>'abnormal')::boolean, false))
     AND NOT EXISTS (SELECT 1 FROM public.gl_event_mappings m WHERE m.org_id = p_org AND m.event_code = 'ABNORMAL_SCRAP'
                     AND m.work_center_code IS NULL AND m.is_active IS TRUE) THEN
    v_out := v_out || 'ABNORMAL_SCRAP_MAPPING_MISSING'::text;
  END IF;
  IF (v_all OR COALESCE((p_needs->>'variance')::boolean, false))
     AND NOT EXISTS (SELECT 1 FROM public.gl_event_mappings m WHERE m.org_id = p_org AND m.event_code = 'MFG_PERIOD_VARIANCE'
                     AND m.work_center_code IS NULL AND m.is_active IS TRUE) THEN
    v_out := v_out || 'STAGE_COST_VARIANCE_ACCOUNT_UNMAPPED'::text;
  END IF;
  SELECT array_agg(m.event_code || COALESCE(' ' || m.work_center_code, '') ORDER BY m.event_code, m.work_center_code NULLS FIRST)
  INTO v_div
  FROM public.gl_event_mappings m
  WHERE m.org_id = p_org AND m.is_active IS TRUE
    AND ((m.event_code IN ('LABOR_APPLIED', 'OH_APPLIED') AND m.debit_account_code IS DISTINCT FROM v_wip)
      OR (m.event_code IN ('ABNORMAL_SCRAP', 'MFG_PERIOD_VARIANCE', 'FG_RECEIPT') AND m.credit_account_code IS DISTINCT FROM v_wip));
  IF v_div IS NOT NULL THEN
    v_out := v_out || ('MFG_WIP_ACCOUNT_DIVERGENT: ' || array_to_string(v_div, ', '));
  END IF;
  RETURN ARRAY(SELECT x FROM unnest(v_out) x ORDER BY x);
END
$fn$;

-- §4.4 (K2, h3, M4): the date of the non-inventory lines: the costing period end when its accounting period is open,
-- else the first day of the first open period after it; a missing period on the way is ACCOUNTING_PERIOD_UNDEFINED.
CREATE FUNCTION wardah_internal.mfg_non_inventory_date_215(p_org uuid, p_period_end date)
RETURNS date
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_day date := p_period_end;
  v_p record;
BEGIN
  LOOP
    SELECT ap.start_date, ap.end_date, ap.status INTO v_p FROM public.accounting_periods ap
    WHERE ap.org_id = p_org AND v_day BETWEEN ap.start_date AND ap.end_date
    ORDER BY ap.start_date DESC LIMIT 1;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ACCOUNTING_PERIOD_UNDEFINED: ' || v_day::text;
    END IF;
    IF v_p.status = 'open'
       AND wardah_internal.rounding_year_state_214(p_org, wardah_internal.rounding_fy_of_214(p_org, v_day)) IS DISTINCT FROM 'close' THEN
      RETURN v_day;
    END IF;
    v_day := v_p.end_date + 1;
  END LOOP;
END
$fn$;

-- §4.10a / §4.14 item 5: GL WIP control minus the subledger of every order (cents): 214 material
-- (Σ round2(cost_material)) plus every 215 stage row. Zero after every 215 transaction.
CREATE FUNCTION wardah_internal.mfg_wip_control_gap_215(p_org uuid)
RETURNS bigint
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT (round(COALESCE((SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
                           WHERE g.org_id = p_org AND g.status = 'posted'
                             AND l.account_id = wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE')), 0) * 100)
          - COALESCE((SELECT sum(round(COALESCE(w.cost_material, 0), 2) * 100) FROM public.stage_wip_log w WHERE w.org_id = p_org), 0)
          - COALESCE((SELECT sum(r.amount_cents) FROM wardah_internal.mfg_wip_stage_ledger_215 r WHERE r.org_id = p_org), 0))::bigint
$fn$;

-- §4.10a: per stage of an order, the subledger (214 material of the stage's logs + its 215 rows) and what the engine
-- says the stage holds: material not yet in a posted calculation + the ending WIP of its latest posted calculation +
-- its completed output not yet taken by a POSTED receiving calculation (non-last stages) or not yet received (last).
CREATE FUNCTION wardah_internal.mfg_stage_recon_215(p_org uuid, p_mo uuid)
RETURNS TABLE(stage_id uuid, seq integer, is_last boolean, subledger_cents bigint, engine_cents bigint,
              material_unposted_cents bigint, ending_wip_cents bigint, output_held_cents bigint)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  WITH st AS (SELECT * FROM wardah_internal.mfg_mo_stages_215(p_mo)),
  mat AS (SELECT w.stage_id, sum(round(COALESCE(w.cost_material, 0), 2) * 100)::bigint AS c
          FROM public.stage_wip_log w WHERE w.org_id = p_org AND w.mo_id = p_mo GROUP BY w.stage_id),
  led AS (SELECT r.stage_id, sum(r.amount_cents)::bigint AS c
          FROM wardah_internal.mfg_wip_stage_ledger_215 r WHERE r.org_id = p_org AND r.mo_id = p_mo GROUP BY r.stage_id),
  pc AS (SELECT c.* FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.org_id = p_org AND c.mo_id = p_mo AND c.state = 'posted'),
  pm AS (SELECT c.stage_id, sum((c.inputs->'material'->>'cents')::numeric)::bigint AS c FROM pc c GROUP BY c.stage_id),
  lp AS (SELECT DISTINCT ON (c.stage_id) c.stage_id, (c.outputs->>'ewip')::numeric::bigint AS ewip
         FROM pc c ORDER BY c.stage_id, c.period_start DESC, c.version_no DESC),
  outp AS (SELECT c.stage_id, sum((c.outputs->>'to')::numeric)::bigint AS c FROM pc c GROUP BY c.stage_id),
  taken AS (SELECT s.stage_id, sum(t.total_cents)::bigint AS c FROM wardah_internal.mfg_stage_transfer_lines_209 t
            JOIN pc s ON s.id = t.source_calc_id
            JOIN wardah_internal.mfg_stage_cost_calcs_209 r ON r.id = t.receiving_calc_id AND r.state = 'posted'
            GROUP BY s.stage_id),
  rec AS (SELECT c.stage_id, sum((c.outputs->>'to')::numeric)::bigint AS c FROM pc c
          WHERE EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipt_sources_215 x WHERE x.calc_id = c.id) GROUP BY c.stage_id)
  SELECT st.stage_id, st.seq, st.is_last,
         COALESCE(mat.c, 0) + COALESCE(led.c, 0),
         (COALESCE(mat.c, 0) - COALESCE(pm.c, 0)) + COALESCE(lp.ewip, 0)
           + COALESCE(outp.c, 0) - CASE WHEN st.is_last THEN COALESCE(rec.c, 0) ELSE COALESCE(taken.c, 0) END,
         COALESCE(mat.c, 0) - COALESCE(pm.c, 0),
         COALESCE(lp.ewip, 0),
         COALESCE(outp.c, 0) - CASE WHEN st.is_last THEN COALESCE(rec.c, 0) ELSE COALESCE(taken.c, 0) END
  FROM st
  LEFT JOIN mat ON mat.stage_id = st.stage_id LEFT JOIN led ON led.stage_id = st.stage_id
  LEFT JOIN pm ON pm.stage_id = st.stage_id LEFT JOIN lp ON lp.stage_id = st.stage_id
  LEFT JOIN outp ON outp.stage_id = st.stage_id LEFT JOIN taken ON taken.stage_id = st.stage_id
  LEFT JOIN rec ON rec.stage_id = st.stage_id
  ORDER BY st.seq, st.stage_id
$fn$;

-- The last statements of every 215 transaction (n1, n3): stage by stage, then the WIP control.
CREATE FUNCTION wardah_internal.mfg_assert_recon_215(p_org uuid, p_mo uuid)
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_r record;
  v_gap bigint;
BEGIN
  FOR v_r IN SELECT x.*, (SELECT s.code FROM public.manufacturing_stages s WHERE s.id = x.stage_id) AS code
             FROM wardah_internal.mfg_stage_recon_215(p_org, p_mo) x
             WHERE x.subledger_cents <> x.engine_cents ORDER BY x.seq LOOP
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = format('MFG_WIP_STAGE_RECON_MISMATCH: stage %s subledger %s engine %s',
      COALESCE(v_r.code, v_r.stage_id::text), round(v_r.subledger_cents / 100.0, 2), round(v_r.engine_cents / 100.0, 2));
  END LOOP;
  v_gap := wardah_internal.mfg_wip_control_gap_215(p_org);
  IF v_gap <> 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = format('MFG_WIP_RECON_UNEXPLAINED: ledger - subledger = %s', round(v_gap / 100.0, 2));
  END IF;
END
$fn$;

-- §4.14 item 4: the 215 poster. Every account postable (214 helper), debit = credit (no rounding line, §4.5), the period
-- of the date, one posted entry through rpc_create_journal_entry, registered with its 215 source in the same transaction.
CREATE FUNCTION wardah_internal.mfg_post_entry_215(p_org uuid, p_date date, p_key text, p_reference_type text,
                                                   p_reference_number text, p_description text, p_lines jsonb,
                                                   p_source text, p_source_ref text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_r record;
  v_debit numeric;
  v_credit numeric;
  v_res jsonb;
BEGIN
  IF p_source NOT IN ('mfg_stage_posting', 'mfg_fg_receipt') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_POSTING_SOURCE_INVALID: ' || COALESCE(p_source, 'NULL');
  END IF;
  FOR v_r IN SELECT DISTINCT (l->>'account_id')::uuid AS account_id, l->>'description' AS role
             FROM jsonb_array_elements(p_lines) l ORDER BY 1, 2 LOOP
    PERFORM wardah_internal.inventory_gl_assert_postable_214(p_org, v_r.account_id, v_r.role);
  END LOOP;
  SELECT sum((l->>'debit')::numeric), sum((l->>'credit')::numeric) INTO v_debit, v_credit FROM jsonb_array_elements(p_lines) l;
  IF v_debit IS DISTINCT FROM v_credit OR v_debit <> round(v_debit, 2) THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = format('MFG_POSTING_ROUNDING_UNEXPECTED: debit %s credit %s', v_debit, v_credit);
  END IF;
  PERFORM wardah_internal.inventory_gl_assert_period_214(p_org, p_date);
  v_res := public.rpc_create_journal_entry(jsonb_build_object(
    'org_id', p_org, 'entry_date', p_date, 'idempotency_key', p_key,
    'reference_type', p_reference_type, 'reference_number', p_reference_number,
    'description', p_description, 'lines', p_lines, 'auto_post', true));
  IF COALESCE((v_res->>'duplicate')::boolean, false) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_ENTRY_ALREADY_POSTED: ' || p_key;
  END IF;
  INSERT INTO wardah_internal.inventory_gl_system_entries_214(entry_id, org_id, source, source_ref)
  VALUES ((v_res->>'entry_id')::uuid, p_org, p_source, p_source_ref);
  RETURN (v_res->>'entry_id')::uuid;
END
$fn$;

-- §4.3.1 item 1: the document writer's units (Σ completed units of the calculations it receives). The check reads the
-- approved units on its own, from the same calculations, never from this value (U1).
CREATE FUNCTION wardah_internal.mfg_fg_receipt_doc_units_215(p_calc_ids uuid[])
RETURNS numeric
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT COALESCE(sum(c.units_completed), 0) FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.id = ANY (p_calc_ids)
$fn$;

-- §4.3: the receipt's SLE row through the 214 value writer (svd = round(value, 4), gl_amount and the pending row by the
-- 214 trigger); the voucher is the receipt document. Returns the row it wrote.
CREATE FUNCTION wardah_internal.mfg_fg_receipt_write_sle_215(p_doc uuid, p_org uuid, p_product uuid, p_warehouse uuid,
                                                             p_units numeric, p_value numeric, p_date date, p_number text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_res jsonb;
  v_id uuid;
BEGIN
  -- The writer holds the inventory GL gate itself (re-entrant: the calling RPC took it first), so the 214 cutover report
  -- counts it as a converted writer (inventory_gl_unconverted_writers_214).
  IF wardah_internal.inventory_gl_gate_take_214(p_org) IS DISTINCT FROM 'p2' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_REQUIRES_INVENTORY_CUTOVER';
  END IF;
  v_res := public.wardah_apply_stock_incoming_value_214(p_org, p_product, p_warehouse, p_units, p_value,
             'Manufacturing FG Receipt 215', p_doc, p_number, p_date, NULL::uuid);
  IF NOT COALESCE((v_res->>'applied')::boolean, false) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_RECEIPT_STOCK_NOT_APPLIED: ' || COALESCE(v_res->>'reason', '');
  END IF;
  SELECT s.id INTO v_id FROM public.stock_ledger_entries s
  WHERE s.voucher_type = 'Manufacturing FG Receipt 215' AND s.voucher_id = p_doc
  ORDER BY s.entry_seq DESC NULLS LAST, s.id LIMIT 1;
  RETURN v_id;
END
$fn$;

-- §4.3.1: the triple quantity match of one receipt, in its transaction, after its SLE row and before its entry.
CREATE FUNCTION wardah_internal.mfg_fg_receipt_check_215(p_doc uuid, p_org uuid, p_mo uuid, p_product uuid, p_warehouse uuid,
                                                         p_units numeric, p_calc_ids uuid[], p_sle uuid)
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_last uuid := wardah_internal.mfg_mo_last_stage_215(p_mo);
  v_approved numeric;
  v_s public.stock_ledger_entries;
  v_bad text[] := '{}';
  v_n bigint;
BEGIN
  -- 1. production = document: approved units read from the source calculations themselves.
  IF cardinality(p_calc_ids) = 0 OR EXISTS (
       SELECT 1 FROM unnest(p_calc_ids) x(id)
       LEFT JOIN wardah_internal.mfg_stage_cost_calcs_209 c ON c.id = x.id
       WHERE c.id IS NULL OR c.org_id <> p_org OR c.mo_id <> p_mo OR c.stage_id IS DISTINCT FROM v_last
          OR c.state NOT IN ('approved', 'posted')
          OR EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipt_sources_215 r WHERE r.calc_id = c.id))
     OR (SELECT count(DISTINCT x) FROM unnest(p_calc_ids) x) <> cardinality(p_calc_ids) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_RECEIPT_SOURCE_INVALID';
  END IF;
  SELECT COALESCE(sum((c.outputs->'units'->>'completed')::numeric), 0) INTO v_approved
  FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.id = ANY (p_calc_ids);
  IF p_units IS DISTINCT FROM v_approved THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = format('MFG_FG_RECEIPT_QTY_MISMATCH: approved %s document %s', v_approved, p_units);
  END IF;
  -- 2. the movement exists.
  IF p_sle IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_RECEIPT_SLE_MISSING';
  END IF;
  SELECT * INTO v_s FROM public.stock_ledger_entries s WHERE s.id = p_sle;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_RECEIPT_SLE_MISSING';
  END IF;
  -- 3. it serves no other document.
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipts_215 r WHERE r.sle_id = p_sle) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_RECEIPT_SLE_REUSED';
  END IF;
  -- 4. it belongs to the document.
  IF v_s.org_id IS DISTINCT FROM p_org THEN v_bad := v_bad || 'org_id'::text; END IF;
  IF v_s.product_id IS DISTINCT FROM p_product THEN v_bad := v_bad || 'product_id'::text; END IF;
  IF v_s.warehouse_id IS DISTINCT FROM p_warehouse THEN v_bad := v_bad || 'warehouse_id'::text; END IF;
  IF v_s.voucher_type IS DISTINCT FROM 'Manufacturing FG Receipt 215' THEN v_bad := v_bad || 'voucher_type'::text; END IF;
  IF v_s.voucher_id IS DISTINCT FROM p_doc THEN v_bad := v_bad || 'voucher_id'::text; END IF;
  IF cardinality(v_bad) > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_RECEIPT_SLE_MISMATCH: ' || array_to_string(v_bad, ',');
  END IF;
  -- 3a. exactly one movement carries the document (review 4).
  SELECT count(*) INTO v_n FROM public.stock_ledger_entries s
  WHERE s.voucher_type = 'Manufacturing FG Receipt 215' AND s.voucher_id = p_doc;
  IF v_n <> 1 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = format('MFG_FG_RECEIPT_SLE_NOT_UNIQUE: %s rows', v_n);
  END IF;
  -- 5. movement = document, exactly.
  IF v_s.actual_qty IS DISTINCT FROM p_units THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = format('MFG_FG_RECEIPT_QTY_MISMATCH: document %s stock %s', p_units, v_s.actual_qty);
  END IF;
END
$fn$;

-- §4.3 / §4.14 item 3: one FG receipt: document, its one SLE row (value writer), the triple check, Dr the warehouse
-- account by gl_amount / Cr WIP by the cents (gap refused), the document's own pending row consumed, and the stage row.
CREATE FUNCTION wardah_internal.mfg_fg_receive_215(p_org uuid, p_mo uuid, p_kind text, p_calc_ids uuid[], p_cents bigint,
                                                   p_key text, p_stage uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_mo record;
  v_doc uuid := gen_random_uuid();
  v_units numeric;
  v_sle uuid;
  v_s record;
  v_wip uuid := wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE');
  v_today date := wardah_internal.org_local_date_212(p_org, now());
  v_entry uuid;
BEGIN
  SELECT m.id, m.order_number, m.fg_warehouse_id, COALESCE(m.product_id, m.item_id) AS product_id INTO v_mo
  FROM public.manufacturing_orders m WHERE m.id = p_mo AND m.org_id = p_org;
  IF v_mo.fg_warehouse_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_WAREHOUSE_REQUIRED';
  END IF;
  PERFORM wardah_internal.inventory_gl_assert_period_214(p_org, v_today);
  v_units := wardah_internal.mfg_fg_receipt_doc_units_215(p_calc_ids);
  v_sle := wardah_internal.mfg_fg_receipt_write_sle_215(v_doc, p_org, v_mo.product_id, v_mo.fg_warehouse_id, v_units,
                                                        p_cents / 100.0, v_today, v_mo.order_number);
  PERFORM wardah_internal.mfg_fg_receipt_check_215(v_doc, p_org, p_mo, v_mo.product_id, v_mo.fg_warehouse_id, v_units,
                                                   p_calc_ids, v_sle);
  SELECT s.gl_amount, s.gl_account_id, s.posting_date INTO v_s FROM public.stock_ledger_entries s WHERE s.id = v_sle;
  IF v_s.gl_amount IS DISTINCT FROM round(p_cents / 100.0, 2) OR v_s.gl_account_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = format('MFG_POSTING_ROUNDING_UNEXPECTED: stock %s receipt %s', v_s.gl_amount, round(p_cents / 100.0, 2));
  END IF;
  v_entry := wardah_internal.mfg_post_entry_215(p_org, v_s.posting_date, p_key, 'MFG_FG_RECEIPT_215', v_mo.order_number,
    'Finished goods receipt ' || COALESCE(v_mo.order_number, ''),
    jsonb_build_array(
      jsonb_build_object('account_id', v_s.gl_account_id, 'debit', v_s.gl_amount, 'credit', 0, 'description', 'fg_inventory'),
      jsonb_build_object('account_id', v_wip, 'debit', 0, 'credit', round(p_cents / 100.0, 2), 'description', 'wip')),
    'mfg_fg_receipt', v_doc::text);
  -- Review 4: only the document's own pending row; any other pending row stays and refuses the commit.
  DELETE FROM wardah_internal.inventory_gl_pending_214
  WHERE xact = pg_catalog.pg_current_xact_id() AND org_id = p_org AND kind = 'sle' AND sle_id = v_sle;
  INSERT INTO wardah_internal.mfg_fg_receipts_215 (id, org_id, mo_id, kind, source_calc_ids, units, amount_cents, warehouse_id,
    product_id, sle_id, journal_id, posted_on, idempotency_key, created_by)
  VALUES (v_doc, p_org, p_mo, p_kind, p_calc_ids, v_units, p_cents, v_mo.fg_warehouse_id, v_mo.product_id, v_sle, v_entry,
          v_s.posting_date, p_key, auth.uid());
  INSERT INTO wardah_internal.mfg_fg_receipt_sources_215 (calc_id, receipt_id, org_id)
  SELECT x, v_doc, p_org FROM unnest(p_calc_ids) x;
  INSERT INTO wardah_internal.mfg_wip_stage_ledger_215 (org_id, mo_id, stage_id, kind, amount_cents, calc_id, receipt_id,
    entry_id, entry_date)
  VALUES (p_org, p_mo, p_stage, 'fg_receipt', -p_cents, CASE WHEN cardinality(p_calc_ids) = 1 THEN p_calc_ids[1] END, v_doc,
          v_entry, v_s.posting_date);
  RETURN v_doc;
END
$fn$;

-- §4.13: the key record, read AFTER authority, serialized per (org, key) by a transaction advisory lock.
CREATE FUNCTION wardah_internal.mfg_idem_replay_215(p_org uuid, p_key text, p_op text, p_target uuid, p_fp text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_r wardah_internal.mfg_idempotency_keys_215;
  v_k jsonb;
BEGIN
  IF p_key IS NULL OR btrim(p_key) = '' OR length(p_key) > 200 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('wardah.mfg_idem_215:' || p_org::text || ':' || p_key, 215));
  SELECT * INTO v_r FROM wardah_internal.mfg_idempotency_keys_215 WHERE org_id = p_org AND idempotency_key = p_key;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  IF v_r.operation <> p_op OR v_r.target_id <> p_target OR v_r.actor IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_IDEMPOTENCY_KEY_REUSED';
  END IF;
  IF v_r.payload_fp <> p_fp THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_POSTING_IDEMPOTENCY_CONFLICT';
  END IF;
  -- The first call's authority is required again on every replay.
  FOR v_k IN SELECT e FROM jsonb_array_elements(v_r.required_keys) e LOOP
    IF (v_k->>'explicit')::boolean THEN
      IF NOT wardah_internal.mfg_has_explicit_215(p_org, v_k->>'key') THEN
        RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_COSTING_POST_DENIED';
      END IF;
    ELSIF NOT COALESCE(public.has_permission(auth.uid(), p_org, (v_k->>'key')::character varying), false) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_ORDER_COMPLETE_DENIED';
    END IF;
  END LOOP;
  RETURN v_r.result || jsonb_build_object('replayed', true);
END
$fn$;

CREATE FUNCTION wardah_internal.mfg_idem_record_215(p_org uuid, p_key text, p_op text, p_target uuid, p_fp text,
                                                    p_required jsonb, p_result jsonb)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $fn$
  INSERT INTO wardah_internal.mfg_idempotency_keys_215 (org_id, idempotency_key, operation, target_id, actor, payload_fp,
    required_keys, result)
  VALUES (p_org, p_key, p_op, p_target, auth.uid(), p_fp, p_required, p_result)
$fn$;

-- Removes this transaction's 214 gate marker for the organization (the 214 posters do the same before returning).
CREATE FUNCTION wardah_internal.mfg_release_gate_marker_215(p_org uuid)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $fn$
  DELETE FROM wardah_internal.inventory_gl_txn_markers_214
  WHERE xact = pg_catalog.pg_current_xact_id() AND kind = 'gate' AND org_id = p_org
$fn$;

-- ---------------------------------------------------------------------------
-- 6. Settlement of a 213 late cost effect (§4.9): the one function owned by wardah_mfg_completion_215; it sets the
--    transaction setting naming the row, updates it, and clears the setting (the 213 guard needs both: role + setting).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.mfg_settle_closed_effect_215(p_effect uuid, p_ref text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  PERFORM pg_catalog.set_config('wardah.mfg_closed_effect_settle_215', p_effect::text, true);
  UPDATE wardah_internal.mfg_closed_order_late_effects_213
     SET status = 'settled', settled_at = now(), settlement_ref = p_ref
   WHERE id = p_effect AND status = 'open';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_CLOSED_ORDER_EFFECT_NOT_OPEN: ' || p_effect::text;
  END IF;
  PERFORM pg_catalog.set_config('wardah.mfg_closed_effect_settle_215', '', true);
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_settle_closed_effect_215(uuid,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION wardah_internal.mfg_settle_closed_effect_215(uuid,text) TO CURRENT_USER;
GRANT USAGE ON SCHEMA wardah_internal TO wardah_mfg_completion_215;
GRANT SELECT, UPDATE ON wardah_internal.mfg_closed_order_late_effects_213 TO wardah_mfg_completion_215;
GRANT EXECUTE ON FUNCTION wardah_internal.mfg_text_norm_213(text) TO wardah_mfg_completion_215;
-- ALTER OWNER needs the new owner's SET membership and CREATE on the schema; both granted and removed here (202 pattern).
GRANT wardah_mfg_completion_215 TO CURRENT_USER WITH SET TRUE, INHERIT FALSE;
GRANT CREATE ON SCHEMA wardah_internal TO wardah_mfg_completion_215;
ALTER FUNCTION wardah_internal.mfg_settle_closed_effect_215(uuid,text) OWNER TO wardah_mfg_completion_215;
REVOKE CREATE ON SCHEMA wardah_internal FROM wardah_mfg_completion_215;
REVOKE wardah_mfg_completion_215 FROM CURRENT_USER;

-- ---------------------------------------------------------------------------
-- 7. Posting (design §4.1, §4.2): the core, shared by the single and the batch RPC. Authority and the key are checked by
--    the caller; the core runs gates 2-14 in order, before any write, then writes, then the reconciliation.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.mfg_post_calc_core_215(p_org uuid, p_calc uuid, p_expected_units numeric)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_uid uuid := auth.uid();
  v_c wardah_internal.mfg_stage_cost_calcs_209;
  v_mo public.manufacturing_orders;
  v_mode text;
  v_gates jsonb;
  v_effects uuid[];
  v_qty_effects bigint;
  v_units_total numeric;
  v_last uuid;
  v_is_last boolean;
  v_to bigint;
  v_abn bigint;
  v_ewip bigint;
  v_var bigint;
  v_mat bigint;
  v_bwip bigint;
  v_tin bigint;
  v_labor bigint;
  v_oh bigint;
  v_pin wardah_internal.mo_fg_receipt_pins_215;
  v_has_pin boolean;
  v_receipt_now boolean := false;
  v_blockers text[];
  v_date date;
  v_today date;
  v_wip uuid;
  v_pinned uuid;
  v_wh public.warehouses;
  v_lines jsonb := '[]'::jsonb;
  v_acc uuid;
  v_entry uuid;
  v_posting uuid := gen_random_uuid();
  v_receipt uuid;
  v_seq integer;
  v_e uuid;
  v_gap bigint;
BEGIN
  SELECT * INTO v_c FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = p_calc AND org_id = p_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'STAGE_COST_CALC_NOT_FOUND';
  END IF;
  -- 2. R4: the poster is not the drafter.
  IF v_c.calculated_by IS NOT DISTINCT FROM v_uid THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_COSTING_POST_SELF_DENIED';
  END IF;
  -- 3. The 214 organization gate is the first lock (§4.11); nothing posts before the cutover.
  v_mode := wardah_internal.inventory_gl_gate_take_214(p_org);
  IF v_mode IS DISTINCT FROM 'p2' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_REQUIRES_INVENTORY_CUTOVER';
  END IF;
  -- Lock order (§4.11): 206 calendar, order advisory lock, order row; WIP logs; calculations in (stage, period) order;
  -- the order's open 213 effects. Products, the warehouse and the accounts are locked later by the writers.
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org, v_c.mo_id);
  PERFORM 1 FROM public.stage_wip_log w WHERE w.org_id = p_org AND w.mo_id = v_c.mo_id ORDER BY w.id FOR UPDATE;
  PERFORM 1 FROM wardah_internal.mfg_stage_cost_calcs_209 c JOIN public.manufacturing_stages s ON s.id = c.stage_id
  WHERE c.mo_id = v_c.mo_id ORDER BY s.order_sequence, c.period_start, c.id FOR UPDATE OF c;
  PERFORM 1 FROM wardah_internal.mfg_closed_order_late_effects_213 e WHERE e.mo_id = v_c.mo_id AND e.status = 'open'
  ORDER BY e.id FOR UPDATE;
  SELECT * INTO v_c FROM wardah_internal.mfg_stage_cost_calcs_209 WHERE id = p_calc;
  SELECT * INTO v_mo FROM public.manufacturing_orders WHERE id = v_c.mo_id;

  -- 4. Current and approved.
  IF v_c.state = 'posted' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_ALREADY_POSTED';
  END IF;
  IF v_c.state <> 'approved' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_NOT_APPROVED: ' || v_c.state;
  END IF;
  -- 5. The 209 approval gates, live.
  v_gates := wardah_internal.mfg_sc_gates_209(p_calc, true);
  IF jsonb_array_length(v_gates) > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = v_gates->>0;
  END IF;
  -- 6. Sources posted.
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_calc_sources_209 s
             JOIN wardah_internal.mfg_stage_cost_calcs_209 x ON x.id = s.source_calc_id
             WHERE s.calc_id = p_calc AND x.state <> 'posted') THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_SOURCE_NOT_POSTED';
  END IF;
  -- 7. Done order: only a variance-only calculation whose every open effect is a cost effect (§4.9, n5).
  IF public.normalize_mo_status(v_mo.status) = 'cancelled' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_ORDER_CANCELLED';
  END IF;
  SELECT array_agg(e.id ORDER BY e.id),
         count(*) FILTER (WHERE wardah_internal.mfg_late_effect_kind_215(e.entry_kind, e.entry_id) = 'quantity')
  INTO v_effects, v_qty_effects
  FROM wardah_internal.mfg_closed_order_late_effects_213 e
  WHERE e.mo_id = v_c.mo_id AND e.stage_id = v_c.stage_id AND e.costing_period_start = v_c.period_start AND e.status = 'open';
  v_units_total := COALESCE((v_c.outputs->'units'->>'bwip')::numeric, 0) + COALESCE((v_c.outputs->'units'->>'received')::numeric, 0)
                 + COALESCE((v_c.outputs->'units'->>'completed')::numeric, 0) + COALESCE((v_c.outputs->'units'->>'ewip')::numeric, 0)
                 + COALESCE((v_c.outputs->'units'->>'spoiled')::numeric, 0);
  IF public.normalize_mo_status(v_mo.status) = 'done' THEN
    IF v_qty_effects > 0 OR v_units_total > 0 THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_LATE_QUANTITY_ON_DONE_ORDER';
    END IF;
    IF v_effects IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ORDER_ALREADY_DONE';
    END IF;
  ELSE
    v_effects := NULL;
  END IF;

  -- The amounts (cents) of the calculation and the balance of its own inputs and outputs.
  v_to := COALESCE((v_c.outputs->>'to')::numeric, 0)::bigint;
  v_abn := COALESCE((v_c.outputs->>'abnormal')::numeric, 0)::bigint;
  v_ewip := COALESCE((v_c.outputs->>'ewip')::numeric, 0)::bigint;
  v_mat := COALESCE((v_c.inputs->'material'->>'cents')::numeric, 0)::bigint;
  SELECT COALESCE(sum(l.amount_cents) FILTER (WHERE l.component = 'labor'), 0),
         COALESCE(sum(l.amount_cents) FILTER (WHERE l.component <> 'labor'), 0)
  INTO v_labor, v_oh
  FROM wardah_internal.mfg_stage_cost_lines_209 l WHERE l.calc_id = p_calc AND l.line_kind = 'load';
  SELECT COALESCE(sum(v.amount_cents), 0) INTO v_var FROM wardah_internal.mfg_stage_period_variances_209 v WHERE v.calc_id = p_calc;
  SELECT COALESCE(sum((x.outputs->>'ewip')::numeric), 0)::bigint INTO v_bwip
  FROM wardah_internal.mfg_stage_cost_calc_sources_209 s JOIN wardah_internal.mfg_stage_cost_calcs_209 x ON x.id = s.source_calc_id
  WHERE s.calc_id = p_calc AND s.kind = 'beginning';
  SELECT COALESCE(sum(t.total_cents), 0) INTO v_tin FROM wardah_internal.mfg_stage_transfer_lines_209 t WHERE t.receiving_calc_id = p_calc;
  IF v_bwip + v_tin + v_mat + v_labor + v_oh <> v_to + v_abn + v_ewip + v_var OR v_labor < 0 OR v_oh < 0 OR v_abn < 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = format(
      'MFG_POSTING_CALC_UNBALANCED: in %s (beginning %s, transferred %s, material %s, load %s) out %s',
      v_bwip + v_tin + v_mat + v_labor + v_oh, v_bwip, v_tin, v_mat, v_labor + v_oh, v_to + v_abn + v_ewip + v_var);
  END IF;
  v_last := wardah_internal.mfg_mo_last_stage_215(v_c.mo_id);
  v_is_last := v_c.stage_id = v_last;
  SELECT * INTO v_pin FROM wardah_internal.mo_fg_receipt_pins_215 WHERE mo_id = v_c.mo_id;
  v_has_pin := FOUND;
  v_receipt_now := v_is_last AND v_has_pin AND v_pin.option = 'on_period_costing' AND v_c.units_completed > 0;

  -- 8. Mappings: one WIP control.
  v_blockers := wardah_internal.mfg_posting_mapping_check_215(p_org,
                  jsonb_build_object('abnormal', v_abn > 0, 'variance', v_var > 0));
  IF cardinality(v_blockers) > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = v_blockers[1];
  END IF;
  -- 9. Periods: the non-inventory date (never a reopened period) and the receipt day.
  v_date := wardah_internal.mfg_non_inventory_date_215(p_org, v_c.period_end);
  PERFORM wardah_internal.inventory_gl_assert_period_214(p_org, v_date);
  v_today := wardah_internal.org_local_date_212(p_org, now());
  IF v_receipt_now THEN
    PERFORM wardah_internal.inventory_gl_assert_period_214(p_org, v_today);
  END IF;
  -- 10. The receipt policy pin of the last stage, its warehouse and item.
  IF v_is_last AND NOT v_has_pin THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_PIN_MISSING';
  END IF;
  IF v_is_last AND v_pin.option NOT IN ('on_completion', 'on_period_costing') THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_OPTION_NOT_AVAILABLE: ' || v_pin.option;
  END IF;
  IF v_receipt_now THEN
    IF v_mo.fg_warehouse_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_WAREHOUSE_REQUIRED';
    END IF;
    SELECT * INTO v_wh FROM public.warehouses w WHERE w.id = v_mo.fg_warehouse_id AND w.org_id = p_org AND w.is_active IS NOT FALSE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_WAREHOUSE_REQUIRED';
    END IF;
    IF v_wh.inventory_account_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_ACCOUNT_REQUIRED: ' || v_wh.id::text;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = COALESCE(v_mo.product_id, v_mo.item_id) AND p.org_id = p_org) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_PRODUCT_MISSING';
    END IF;
  END IF;
  -- 11. Material: the calculation's material is its WIP log's cost_material.
  IF v_c.stage_wip_log_id IS NOT NULL
     AND (SELECT round(COALESCE(w.cost_material, 0), 2) * 100 FROM public.stage_wip_log w WHERE w.id = v_c.stage_wip_log_id) <> v_mat THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COST_MATERIAL_MISMATCH';
  END IF;
  -- 12. The WIP account pinned at the first 215 posting of the organization.
  v_wip := wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE');
  SELECT p.account_id INTO v_pinned FROM wardah_internal.mfg_wip_account_pin_215 p WHERE p.org_id = p_org;
  IF FOUND AND v_pinned IS DISTINCT FROM v_wip THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_WIP_ACCOUNT_CHANGED';
  END IF;
  -- 13. No 214 source of another writer pending in this transaction.
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214 p WHERE p.xact = pg_catalog.pg_current_xact_id()) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_FOREIGN_PENDING';
  END IF;
  -- 11 (continued): every material that reached WIP is in the ledger (WIP control = subledger before any write).
  v_gap := wardah_internal.mfg_wip_control_gap_215(p_org);
  IF v_gap <> 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = format('MFG_POSTING_MATERIAL_NOT_IN_GL: ledger - subledger = %s', round(v_gap / 100.0, 2));
  END IF;
  -- 14. A positive-quantity output with zero value is refused for now (review 2, P1-2).
  IF v_c.units_completed > 0 AND v_to = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_OUTPUT_ZERO_VALUE_UNSUPPORTED';
  END IF;
  IF p_expected_units IS NOT NULL AND p_expected_units IS DISTINCT FROM v_c.units_completed THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = format('MFG_POSTING_EXPECTED_UNITS_MISMATCH: calculation %s request %s', v_c.units_completed, p_expected_units);
  END IF;

  -- Writes. (a) The non-inventory entry: Dr WIP / Cr applied labor and overhead (per work center, else general);
  -- Dr abnormal loss / Cr WIP; Dr period variance / Cr WIP.
  IF v_labor + v_oh > 0 THEN
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('account_id', v_wip, 'debit', round((v_labor + v_oh) / 100.0, 2),
                                                               'credit', 0, 'description', 'wip'));
    SELECT v_lines || COALESCE(jsonb_agg(jsonb_build_object('account_id', x.acc, 'debit', 0, 'credit', round(x.cents / 100.0, 2),
                                                            'description', x.role) ORDER BY x.role, x.acc), '[]'::jsonb)
    INTO v_lines
    FROM (SELECT wardah_internal.mfg_event_account_215(p_org, CASE WHEN l.component = 'labor' THEN 'LABOR_APPLIED' ELSE 'OH_APPLIED' END,
                                                       l.work_center_id, 'credit') AS acc,
                 CASE WHEN l.component = 'labor' THEN 'labor_applied' ELSE 'overhead_applied' END AS role,
                 sum(l.amount_cents) AS cents
          FROM wardah_internal.mfg_stage_cost_lines_209 l
          WHERE l.calc_id = p_calc AND l.line_kind = 'load' AND l.amount_cents <> 0
          GROUP BY 1, 2) x;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_lines) e WHERE e->>'account_id' IS NULL) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE: applied account missing';
    END IF;
  END IF;
  IF v_abn > 0 THEN
    v_acc := wardah_internal.mfg_event_account_215(p_org, 'ABNORMAL_SCRAP', NULL, 'debit');
    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object('account_id', v_acc, 'debit', round(v_abn / 100.0, 2), 'credit', 0, 'description', 'abnormal_scrap'),
      jsonb_build_object('account_id', v_wip, 'debit', 0, 'credit', round(v_abn / 100.0, 2), 'description', 'wip'));
  END IF;
  IF v_var > 0 THEN
    v_acc := wardah_internal.mfg_event_account_215(p_org, 'MFG_PERIOD_VARIANCE', NULL, 'debit');
    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object('account_id', v_acc, 'debit', round(v_var / 100.0, 2), 'credit', 0, 'description', 'period_variance'),
      jsonb_build_object('account_id', v_wip, 'debit', 0, 'credit', round(v_var / 100.0, 2), 'description', 'wip'));
  END IF;
  IF jsonb_array_length(v_lines) > 0 THEN
    v_entry := wardah_internal.mfg_post_entry_215(p_org, v_date, 'mfg-post-215:' || p_calc::text, 'MFG_STAGE_POSTING_215',
      v_mo.order_number, 'Stage cost posting ' || COALESCE(v_mo.order_number, '') || ' ' || to_char(v_c.period_start, 'YYYY-MM'),
      v_lines, 'mfg_stage_posting', v_posting::text);
  END IF;
  -- (b) The receipt (on_period_costing, last stage with completed units), dated by its SLE row.
  IF v_receipt_now THEN
    v_receipt := wardah_internal.mfg_fg_receive_215(p_org, v_c.mo_id, 'period_costing', ARRAY[p_calc], v_to,
                                                    'mfg-fg-215:' || p_calc::text, v_c.stage_id);
  END IF;
  -- (c) The posting row, the stage rows, stage_costs, the settled effects, the WIP pin, then the state (last write).
  INSERT INTO wardah_internal.mfg_stage_cost_postings_215 (id, org_id, mo_id, stage_id, period_start, calc_id, is_last_stage,
    units_completed, output_cents, entry_id, entry_date, receipt_id, settled_effect_ids, posted_by)
  VALUES (v_posting, p_org, v_c.mo_id, v_c.stage_id, v_c.period_start, p_calc, v_is_last, v_c.units_completed, v_to, v_entry,
          v_date, v_receipt, COALESCE(v_effects, '{}'), v_uid);
  INSERT INTO wardah_internal.mfg_wip_stage_ledger_215 (org_id, mo_id, stage_id, kind, amount_cents, calc_id, posting_id,
    entry_id, entry_date)
  SELECT p_org, v_c.mo_id, v_c.stage_id, x.kind, x.cents, p_calc, v_posting, v_entry, v_date
  FROM (VALUES ('labor', v_labor), ('overhead', v_oh), ('abnormal', -v_abn), ('period_variance', -v_var)) x(kind, cents)
  WHERE x.cents <> 0;
  -- Transfers into this calculation: out of the source stage and into this one, when the RECEIVING calculation is posted.
  INSERT INTO wardah_internal.mfg_wip_stage_ledger_215 (org_id, mo_id, stage_id, kind, amount_cents, calc_id, posting_id,
    entry_id, entry_date)
  SELECT p_org, v_c.mo_id, x.stage_id, x.kind, x.cents, p_calc, v_posting, NULL, v_date
  FROM (SELECT s.stage_id, 'transfer_out' AS kind, -sum(t.total_cents) AS cents, 1 AS o
        FROM wardah_internal.mfg_stage_transfer_lines_209 t JOIN wardah_internal.mfg_stage_cost_calcs_209 s ON s.id = t.source_calc_id
        WHERE t.receiving_calc_id = p_calc GROUP BY s.stage_id
        UNION ALL
        SELECT v_c.stage_id, 'transfer_in', sum(t.total_cents), 2
        FROM wardah_internal.mfg_stage_transfer_lines_209 t WHERE t.receiving_calc_id = p_calc
        HAVING count(*) > 0) x
  WHERE x.cents <> 0
  ORDER BY x.o, x.stage_id;
  SELECT GREATEST(COALESCE(s.order_sequence, 1), 1) INTO v_seq FROM public.manufacturing_stages s WHERE s.id = v_c.stage_id;
  INSERT INTO public.stage_costs (org_id, manufacturing_order_id, stage_number, mode, is_final, stage_id, period_start, calc_id,
    posting_id, good_qty, scrap_qty, abnormal_scrap_qty, wip_beginning_qty, wip_end_qty, transferred_in, dm_cost, dl_cost, moh_cost,
    wip_beginning_cost, abnormal_scrap_cost, current_period_cost, total_cost, unit_cost, incremental_cost, abnormal_cost,
    period_variance_cost, ending_wip_cost, transferred_out_cost, created_by, notes)
  VALUES (p_org, v_c.mo_id, v_seq, 'actual', v_is_last, v_c.stage_id, v_c.period_start, p_calc, v_posting,
          v_c.units_completed, COALESCE((v_c.outputs->'units'->>'spoiled')::numeric, 0),
          COALESCE((v_c.outputs->'units'->>'abnormal')::numeric, 0), COALESCE((v_c.outputs->'units'->>'bwip')::numeric, 0),
          COALESCE((v_c.outputs->'units'->>'ewip')::numeric, 0), round(v_tin / 100.0, 2), round(v_mat / 100.0, 2),
          round(v_labor / 100.0, 2), round(v_oh / 100.0, 2), round(v_bwip / 100.0, 2), round(v_abn / 100.0, 2),
          round((v_mat + v_labor + v_oh) / 100.0, 2), round((v_to + v_abn + v_ewip + v_var) / 100.0, 2),
          CASE WHEN v_c.units_completed > 0 THEN round(v_to / 100.0 / v_c.units_completed, 6) ELSE 0 END,
          round((v_mat + v_labor + v_oh) / 100.0, 2), round(v_abn / 100.0, 2), round(v_var / 100.0, 2), round(v_ewip / 100.0, 2),
          round(v_to / 100.0, 2), v_uid, 'M215 posting of calculation ' || p_calc::text);
  IF v_effects IS NOT NULL THEN
    FOREACH v_e IN ARRAY v_effects LOOP
      PERFORM wardah_internal.mfg_settle_closed_effect_215(v_e, COALESCE(v_entry, v_posting)::text);
    END LOOP;
  END IF;
  INSERT INTO wardah_internal.mfg_wip_account_pin_215 (org_id, account_id, pinned_by) VALUES (p_org, v_wip, v_uid)
  ON CONFLICT (org_id) DO NOTHING;
  UPDATE wardah_internal.mfg_stage_cost_calcs_209 SET state = 'posted' WHERE id = p_calc;
  -- Last statements: stage by stage, then the WIP control (n1, n3). INVENTORY_GL_POSTING_MISSING is 214's at COMMIT.
  PERFORM wardah_internal.mfg_assert_recon_215(p_org, v_c.mo_id);
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org, v_uid, 'manufacturing.stage_cost.post', 'mfg_stage_cost_calc', p_calc::text,
          jsonb_build_object('posting_id', v_posting, 'entry_id', v_entry, 'entry_date', v_date, 'receipt_id', v_receipt,
                             'labor', v_labor, 'overhead', v_oh, 'abnormal', v_abn, 'variance', v_var, 'output', v_to),
          jsonb_build_object('source', 'rpc_post_stage_cost_215', 'migration', 215, 'settled_effects', v_effects));
  RETURN jsonb_build_object('calc_id', p_calc, 'posting_id', v_posting, 'mo_id', v_c.mo_id, 'stage_id', v_c.stage_id,
    'period_start', v_c.period_start, 'entry_id', v_entry, 'entry_date', v_date, 'receipt_id', v_receipt,
    'receipt', CASE WHEN v_receipt IS NULL THEN NULL ELSE (SELECT jsonb_build_object('units', r.units,
                 'amount', round(r.amount_cents / 100.0, 2), 'sle_id', r.sle_id, 'journal_id', r.journal_id, 'posted_on', r.posted_on)
               FROM wardah_internal.mfg_fg_receipts_215 r WHERE r.id = v_receipt) END,
    'labor', round(v_labor / 100.0, 2), 'overhead', round(v_oh / 100.0, 2), 'abnormal', round(v_abn / 100.0, 2),
    'period_variance', round(v_var / 100.0, 2), 'output', round(v_to / 100.0, 2), 'ending_wip', round(v_ewip / 100.0, 2),
    'settled_effects', to_jsonb(COALESCE(v_effects, '{}')));
END
$fn$;

CREATE FUNCTION public.rpc_post_stage_cost_215(p_org_id uuid, p_calc_id uuid, p_idempotency_key text,
                                               p_expected_units numeric DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_fp text;
  v_hit jsonb;
  v_res jsonb;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  -- 1. explicit grant (no Org Admin / Super Admin bypass).
  IF NOT wardah_internal.mfg_has_explicit_215(p_org_id, 'manufacturing.costing.post') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_COSTING_POST_DENIED';
  END IF;
  -- 2. R4, then 2a. the key record (after authority, n2).
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_calcs_209 c
             WHERE c.id = p_calc_id AND c.org_id = p_org_id AND c.calculated_by IS NOT DISTINCT FROM auth.uid()) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_COSTING_POST_SELF_DENIED';
  END IF;
  v_fp := md5(concat_ws('|', 'post_calc', p_calc_id::text, COALESCE(p_expected_units::text, '')));
  v_hit := wardah_internal.mfg_idem_replay_215(p_org_id, p_idempotency_key, 'post_calc', p_calc_id, v_fp);
  IF v_hit IS NOT NULL THEN
    RETURN v_hit;
  END IF;
  v_res := wardah_internal.mfg_post_calc_core_215(p_org_id, p_calc_id, p_expected_units);
  PERFORM wardah_internal.mfg_idem_record_215(p_org_id, p_idempotency_key, 'post_calc', p_calc_id, v_fp,
    jsonb_build_array(jsonb_build_object('key', 'manufacturing.costing.post', 'explicit', true)), v_res);
  PERFORM wardah_internal.mfg_release_gate_marker_215(p_org_id);
  RETURN v_res || jsonb_build_object('replayed', false);
END
$fn$;

CREATE FUNCTION public.rpc_post_mo_period_215(p_org_id uuid, p_mo_id uuid, p_period_start date, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_fp text;
  v_hit jsonb;
  v_ids uuid[];
  v_id uuid;
  v_out jsonb := '[]'::jsonb;
  v_res jsonb;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT wardah_internal.mfg_has_explicit_215(p_org_id, 'manufacturing.costing.post') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_COSTING_POST_DENIED';
  END IF;
  v_fp := md5(concat_ws('|', 'post_mo_period', p_mo_id::text, p_period_start::text));
  v_hit := wardah_internal.mfg_idem_replay_215(p_org_id, p_idempotency_key, 'post_mo_period', p_mo_id, v_fp);
  IF v_hit IS NOT NULL THEN
    RETURN v_hit;
  END IF;
  IF wardah_internal.inventory_gl_gate_take_214(p_org_id) IS DISTINCT FROM 'p2' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_REQUIRES_INVENTORY_CUTOVER';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, p_mo_id);
  SELECT array_agg(c.id ORDER BY s.order_sequence, c.id) INTO v_ids
  FROM wardah_internal.mfg_stage_cost_calcs_209 c JOIN public.manufacturing_stages s ON s.id = c.stage_id
  WHERE c.org_id = p_org_id AND c.mo_id = p_mo_id AND c.period_start = p_period_start AND c.state = 'approved';
  IF v_ids IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_NOTHING_TO_POST';
  END IF;
  FOREACH v_id IN ARRAY v_ids LOOP
    v_out := v_out || jsonb_build_array(wardah_internal.mfg_post_calc_core_215(p_org_id, v_id, NULL));
  END LOOP;
  v_res := jsonb_build_object('mo_id', p_mo_id, 'period_start', p_period_start, 'postings', v_out);
  PERFORM wardah_internal.mfg_idem_record_215(p_org_id, p_idempotency_key, 'post_mo_period', p_mo_id, v_fp,
    jsonb_build_array(jsonb_build_object('key', 'manufacturing.costing.post', 'explicit', true)), v_res);
  PERFORM wardah_internal.mfg_release_gate_marker_215(p_org_id);
  RETURN v_res || jsonb_build_object('replayed', false);
END
$fn$;

-- ---------------------------------------------------------------------------
-- 8. The single path to `done` (design §4.7).
-- ---------------------------------------------------------------------------
-- Review 5, P1-2: the approved entries of an order with no posted calculation of their (stage, costing period).
-- Counted: production records (good and spoiled units), labor and machine inputs (a count input is not read by 209),
-- stage moves (both stages of a transfer), period counts. The costing period is the one 213 wrote at the approval
-- (a legacy row without it: its execution month, as 209 reads it).
CREATE FUNCTION wardah_internal.mfg_uncosted_entries_215(p_mo uuid)
RETURNS TABLE (kind text, entry_id uuid, stage_id uuid, period_start date)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  WITH e AS (
    SELECT 'production_record'::text AS kind, r.id AS entry_id, r.stage_id,
           COALESCE(r.costing_period_start, r.execution_period_start) AS period_start
    FROM wardah_internal.mfg_production_records_206 r WHERE r.mo_id = p_mo AND r.status = 'approved'
    UNION ALL
    SELECT 'production_input', i.id, i.stage_id, COALESCE(i.costing_period_start, i.execution_period_start)
    FROM wardah_internal.mfg_production_inputs_206 i
    WHERE i.mo_id = p_mo AND i.status = 'approved' AND i.input_kind <> 'count'
    UNION ALL
    SELECT 'stage_move', m.id, x.stage_id, m.period_start
    FROM wardah_internal.mfg_stage_moves_209 m
    CROSS JOIN LATERAL (VALUES (m.from_stage_id), (m.to_stage_id)) x(stage_id)
    WHERE m.mo_id = p_mo AND m.status = 'approved' AND x.stage_id IS NOT NULL
    UNION ALL
    SELECT 'period_count', n.id, n.stage_id, n.period_start
    FROM wardah_internal.mfg_stage_period_counts_209 n WHERE n.mo_id = p_mo AND n.status = 'approved'
  )
  SELECT e.kind, e.entry_id, e.stage_id, e.period_start FROM e
  WHERE NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_calcs_209 c
                    WHERE c.mo_id = p_mo AND c.stage_id = e.stage_id AND c.period_start = e.period_start
                      AND c.state = 'posted')
$fn$;

CREATE FUNCTION public.rpc_complete_manufacturing_order_215(p_org_id uuid, p_mo_id uuid, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_uid uuid;
  v_fp text;
  v_hit jsonb;
  v_mo public.manufacturing_orders;
  v_pin wardah_internal.mo_fg_receipt_pins_215;
  v_last uuid;
  v_await uuid[];
  v_await_cents bigint;
  v_needs_post boolean;
  v_wh public.warehouses;
  v_receipt uuid;
  v_units numeric;
  v_cents bigint;
  v_made numeric;
  v_docs numeric;
  v_stock numeric;
  v_scrap numeric;
  v_today date;
  v_r record;
  v_list text;
  v_pinned uuid;
  v_blockers text[];
  v_res jsonb;
  v_completion uuid := gen_random_uuid();
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  v_uid := auth.uid();
  IF NOT COALESCE(public.has_permission(v_uid, p_org_id, 'manufacturing.orders.complete'), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_ORDER_COMPLETE_DENIED';
  END IF;
  v_fp := md5('complete|' || p_mo_id::text);
  v_hit := wardah_internal.mfg_idem_replay_215(p_org_id, p_idempotency_key, 'complete', p_mo_id, v_fp);
  IF v_hit IS NOT NULL THEN
    RETURN v_hit;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.manufacturing_orders WHERE id = p_mo_id AND org_id = p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_PRODUCTION_MO_NOT_FOUND';
  END IF;
  IF wardah_internal.inventory_gl_gate_take_214(p_org_id) IS DISTINCT FROM 'p2' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_REQUIRES_INVENTORY_CUTOVER';
  END IF;
  PERFORM wardah_internal.mfg_sc_lock_mo_209(p_org_id, p_mo_id);
  PERFORM 1 FROM public.work_orders w WHERE w.mo_id = p_mo_id ORDER BY w.id FOR UPDATE;
  PERFORM 1 FROM public.stage_wip_log w WHERE w.org_id = p_org_id AND w.mo_id = p_mo_id ORDER BY w.id FOR UPDATE;
  PERFORM 1 FROM wardah_internal.mfg_stage_cost_calcs_209 c JOIN public.manufacturing_stages s ON s.id = c.stage_id
  WHERE c.mo_id = p_mo_id ORDER BY s.order_sequence, c.period_start, c.id FOR UPDATE OF c;
  SELECT * INTO v_mo FROM public.manufacturing_orders WHERE id = p_mo_id;
  IF public.normalize_mo_status(v_mo.status) = 'done' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ORDER_ALREADY_DONE';
  END IF;
  IF public.normalize_mo_status(v_mo.status) = 'cancelled' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ORDER_CANCELLED';
  END IF;
  v_last := wardah_internal.mfg_mo_last_stage_215(p_mo_id);
  SELECT * INTO v_pin FROM wardah_internal.mo_fg_receipt_pins_215 WHERE mo_id = p_mo_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_PIN_MISSING';
  END IF;
  SELECT array_agg(c.id ORDER BY c.period_start, c.id), COALESCE(sum((c.outputs->>'to')::numeric), 0)::bigint
  INTO v_await, v_await_cents
  FROM wardah_internal.mfg_stage_cost_calcs_209 c
  WHERE c.mo_id = p_mo_id AND c.stage_id = v_last AND c.state = 'posted' AND c.units_completed > 0
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipt_sources_215 x WHERE x.calc_id = c.id);
  v_needs_post := v_pin.option = 'on_completion' AND v_await IS NOT NULL;
  -- 1. A completion that writes a receipt is a financial posting: the explicit grant too (s3).
  IF v_needs_post AND NOT wardah_internal.mfg_has_explicit_215(p_org_id, 'manufacturing.costing.post') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_COSTING_POST_DENIED';
  END IF;
  -- 2. Conditions, by units (review 2, P1-1).
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_calcs_209 c
             WHERE c.mo_id = p_mo_id AND c.state IN ('calculated', 'approved', 'stale')) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COMPLETE_UNPOSTED_CALCULATION';
  END IF;
  SELECT string_agg(s.code, ', ' ORDER BY s.order_sequence) INTO v_list
  FROM (SELECT DISTINCT ON (c.stage_id) c.stage_id, (c.outputs->'units'->>'ewip')::numeric AS ewip
        FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.mo_id = p_mo_id AND c.state = 'posted'
        ORDER BY c.stage_id, c.period_start DESC, c.version_no DESC) l
  JOIN public.manufacturing_stages s ON s.id = l.stage_id
  WHERE l.ewip > 0;
  IF v_list IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COMPLETE_WIP_REMAINS: ' || v_list;
  END IF;
  SELECT string_agg(s.code, ', ' ORDER BY s.order_sequence) INTO v_list
  FROM (SELECT c.stage_id, sum(c.units_completed) - COALESCE((
          SELECT sum(t.units) FROM wardah_internal.mfg_stage_transfer_lines_209 t
          JOIN wardah_internal.mfg_stage_cost_calcs_209 sc ON sc.id = t.source_calc_id
          JOIN wardah_internal.mfg_stage_cost_calcs_209 rc ON rc.id = t.receiving_calc_id
          WHERE t.mo_id = p_mo_id AND sc.stage_id = c.stage_id AND sc.state = 'posted' AND rc.state = 'posted'), 0) AS held
        FROM wardah_internal.mfg_stage_cost_calcs_209 c
        WHERE c.mo_id = p_mo_id AND c.state = 'posted' AND c.stage_id IS DISTINCT FROM v_last
        GROUP BY c.stage_id) h
  JOIN public.manufacturing_stages s ON s.id = h.stage_id
  WHERE h.held > 0;
  IF v_list IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COMPLETE_TRANSFER_PENDING: ' || v_list;
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_production_records_206 r WHERE r.mo_id = p_mo_id AND r.status IN ('draft', 'submitted'))
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_production_inputs_206 i WHERE i.mo_id = p_mo_id AND i.status IN ('draft', 'submitted'))
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_moves_209 m WHERE m.mo_id = p_mo_id AND m.status = 'recorded')
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_period_counts_209 n WHERE n.mo_id = p_mo_id AND n.status = 'recorded')
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_late_qty_reconciliations_213 q WHERE q.mo_id = p_mo_id
                AND (q.status = 'recorded' OR (q.status = 'approved' AND q.consumed_at IS NULL))) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COMPLETE_PENDING_ENTRIES';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_closed_order_late_effects_213 e WHERE e.mo_id = p_mo_id AND e.status = 'open') THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_CLOSED_ORDER_EFFECTS_OPEN';
  END IF;
  -- Review 5, P1-2: every approved entry that moves cost or units (production record, labor or machine input, stage
  -- move, period count) belongs to a posted calculation of its stage and costing period; otherwise its cost or its
  -- units would never reach WIP, the receipt or a variance (November posted, December labor approved with no December
  -- calculation). Under the order lock, which every 206/209/213 approval takes too.
  SELECT format('%s %s %s', u.kind, COALESCE(s.code, u.stage_id::text), to_char(u.period_start, 'YYYY-MM'))
  INTO v_list
  FROM wardah_internal.mfg_uncosted_entries_215(p_mo_id) u
  LEFT JOIN public.manufacturing_stages s ON s.id = u.stage_id
  ORDER BY u.period_start, s.order_sequence, u.kind
  LIMIT 1;
  IF v_list IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COMPLETE_UNCOSTED_ENTRY: ' || v_list;
  END IF;
  IF EXISTS (SELECT 1 FROM public.stage_wip_log w
             WHERE w.mo_id = p_mo_id AND round(COALESCE(w.cost_material, 0), 2) <> 0
               AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_calcs_209 c
                               WHERE c.stage_wip_log_id = w.id AND c.state = 'posted')) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COMPLETE_WIP_ROW_OPEN';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214 p WHERE p.xact = pg_catalog.pg_current_xact_id()) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTING_FOREIGN_PENDING';
  END IF;
  SELECT p.account_id INTO v_pinned FROM wardah_internal.mfg_wip_account_pin_215 p WHERE p.org_id = p_org_id;
  IF FOUND AND v_pinned IS DISTINCT FROM wardah_internal.inventory_gl_event_account_214(p_org_id, 'MATERIAL_ISSUE') THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_WIP_ACCOUNT_CHANGED';
  END IF;

  -- 3. on_completion: one receipt of every layer awaiting it, one SLE row.
  IF v_needs_post THEN
    v_blockers := ARRAY(SELECT b FROM unnest(wardah_internal.mfg_posting_mapping_check_215(p_org_id, '{}'::jsonb)) b
                        WHERE b LIKE 'MFG_WIP_ACCOUNT_DIVERGENT%' OR b = 'MATERIAL_ISSUE_MAPPING_MISSING');
    IF cardinality(v_blockers) > 0 THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = v_blockers[1];
    END IF;
    PERFORM wardah_internal.inventory_gl_assert_period_214(p_org_id, wardah_internal.org_local_date_212(p_org_id, now()));
    IF v_mo.fg_warehouse_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_WAREHOUSE_REQUIRED';
    END IF;
    SELECT * INTO v_wh FROM public.warehouses w WHERE w.id = v_mo.fg_warehouse_id AND w.org_id = p_org_id AND w.is_active IS NOT FALSE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_WAREHOUSE_REQUIRED';
    END IF;
    IF v_wh.inventory_account_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_ACCOUNT_REQUIRED: ' || v_wh.id::text;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = COALESCE(v_mo.product_id, v_mo.item_id) AND p.org_id = p_org_id) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_PRODUCT_MISSING';
    END IF;
    v_receipt := wardah_internal.mfg_fg_receive_215(p_org_id, p_mo_id, 'completion', v_await, v_await_cents,
                                                    'mfg-fg-215:complete:' || p_mo_id::text, v_last);
  END IF;
  SELECT COALESCE(sum(r.units), 0), COALESCE(sum(r.amount_cents), 0) INTO v_units, v_cents
  FROM wardah_internal.mfg_fg_receipts_215 r WHERE r.mo_id = p_mo_id;
  IF v_units = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COMPLETE_NOTHING_RECEIVED';
  END IF;
  -- 4a. After the receipt, before the state: value per stage, then units apart from money (review 2 and 3).
  FOR v_r IN SELECT x.*, (SELECT s.code FROM public.manufacturing_stages s WHERE s.id = x.stage_id) AS code
             FROM wardah_internal.mfg_stage_recon_215(p_org_id, p_mo_id) x WHERE x.engine_cents <> 0 ORDER BY x.seq LOOP
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = format('MFG_COMPLETE_WIP_VALUE_REMAINS: stage %s %s',
      COALESCE(v_r.code, v_r.stage_id::text), round(v_r.engine_cents / 100.0, 2));
  END LOOP;
  SELECT COALESCE(sum(c.units_completed), 0) INTO v_made FROM wardah_internal.mfg_stage_cost_calcs_209 c
  WHERE c.mo_id = p_mo_id AND c.stage_id = v_last AND c.state = 'posted';
  IF v_made <> v_units THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = format('MFG_COMPLETE_FG_UNITS_MISMATCH: completed %s received %s', v_made, v_units);
  END IF;
  SELECT COALESCE(sum(r.units), 0), COALESCE(sum(s.actual_qty), 0) INTO v_docs, v_stock
  FROM wardah_internal.mfg_fg_receipts_215 r LEFT JOIN public.stock_ledger_entries s ON s.id = r.sle_id
  WHERE r.mo_id = p_mo_id;
  IF v_docs <> v_units OR v_stock <> v_units THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = format('MFG_COMPLETE_FG_UNITS_MISMATCH: documents %s stock %s received %s', v_docs, v_stock, v_units);
  END IF;
  -- 4. The figures, then `done` as the last write (contract §22.3 item 12), under this transaction's marker row.
  SELECT COALESCE(sum((c.outputs->'units'->>'spoiled')::numeric), 0) INTO v_scrap
  FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.mo_id = p_mo_id AND c.state = 'posted';
  v_today := wardah_internal.org_local_date_212(p_org_id, now());
  INSERT INTO wardah_internal.mfg_completion_txn_markers_215 (mo_id) VALUES (p_mo_id);
  INSERT INTO wardah_internal.mfg_completions_215 (id, org_id, mo_id, idempotency_key, receipt_id, completed_quantity,
    scrap_quantity, total_cost, unit_cost, completed_date, completed_by)
  VALUES (v_completion, p_org_id, p_mo_id, p_idempotency_key, v_receipt, v_units, v_scrap, round(v_cents / 100.0, 2),
          round(v_cents / 100.0 / v_units, 6), v_today, v_uid);
  UPDATE public.manufacturing_orders
     SET completed_quantity = v_units, scrap_quantity = v_scrap, total_cost = round(v_cents / 100.0, 2),
         unit_cost = round(v_cents / 100.0 / v_units, 6), completed_date = v_today
   WHERE id = p_mo_id;
  UPDATE public.manufacturing_orders SET status = 'done' WHERE id = p_mo_id;
  DELETE FROM wardah_internal.mfg_completion_txn_markers_215
  WHERE xact = pg_catalog.pg_current_xact_id() AND mo_id = p_mo_id;
  PERFORM wardah_internal.mfg_assert_recon_215(p_org_id, p_mo_id);
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, v_uid, 'manufacturing.order.complete', 'manufacturing_order', p_mo_id::text,
          jsonb_build_object('completion_id', v_completion, 'receipt_id', v_receipt, 'completed_quantity', v_units,
                             'total_cost', round(v_cents / 100.0, 2)),
          jsonb_build_object('source', 'rpc_complete_manufacturing_order_215', 'migration', 215));
  v_res := jsonb_build_object('mo_id', p_mo_id, 'status', 'done', 'completion_id', v_completion, 'receipt_id', v_receipt,
    'completed_quantity', v_units, 'scrap_quantity', v_scrap, 'total_cost', round(v_cents / 100.0, 2),
    'unit_cost', round(v_cents / 100.0 / v_units, 6), 'completed_date', v_today);
  PERFORM wardah_internal.mfg_idem_record_215(p_org_id, p_idempotency_key, 'complete', p_mo_id, v_fp,
    jsonb_build_array(jsonb_build_object('key', 'manufacturing.orders.complete', 'explicit', false))
    || CASE WHEN v_needs_post THEN jsonb_build_array(jsonb_build_object('key', 'manufacturing.costing.post', 'explicit', true))
            ELSE '[]'::jsonb END,
    v_res);
  PERFORM wardah_internal.mfg_release_gate_marker_215(p_org_id);
  RETURN v_res || jsonb_build_object('replayed', false);
END
$fn$;

-- ---------------------------------------------------------------------------
-- 9. Guards (§4.7.1, §4.2, §4.8).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.mfg_done_guard_215()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_marker boolean;
  v_new_done boolean;
  v_cols boolean;
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_DONE_ORDER_IMMUTABLE: truncate';
  END IF;
  IF TG_OP = 'DELETE' THEN
    IF public.normalize_mo_status(OLD.status) = 'done' THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_DONE_ORDER_IMMUTABLE: delete';
    END IF;
    RETURN OLD;
  END IF;
  v_new_done := public.normalize_mo_status(NEW.status) IS NOT DISTINCT FROM 'done';
  v_marker := EXISTS (SELECT 1 FROM wardah_internal.mfg_completion_txn_markers_215 m
                      WHERE m.xact = pg_catalog.pg_current_xact_id() AND m.mo_id = NEW.id);
  IF TG_OP = 'UPDATE' THEN
    v_cols := (NEW.completed_quantity, NEW.scrap_quantity, NEW.total_cost, NEW.unit_cost, NEW.completed_date)
              IS DISTINCT FROM (OLD.completed_quantity, OLD.scrap_quantity, OLD.total_cost, OLD.unit_cost, OLD.completed_date);
    IF public.normalize_mo_status(OLD.status) IS NOT DISTINCT FROM 'done' THEN
      IF NOT v_new_done OR v_cols OR NEW.id IS DISTINCT FROM OLD.id OR NEW.org_id IS DISTINCT FROM OLD.org_id
         OR NEW.fg_warehouse_id IS DISTINCT FROM OLD.fg_warehouse_id THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_DONE_ORDER_IMMUTABLE';
      END IF;
      RETURN NEW;
    END IF;
    IF NEW.fg_warehouse_id IS DISTINCT FROM OLD.fg_warehouse_id
       AND EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipts_215 r WHERE r.mo_id = OLD.id) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_WAREHOUSE_LOCKED';
    END IF;
    IF public.normalize_mo_status(NEW.status) IS NOT DISTINCT FROM 'cancelled'
       AND public.normalize_mo_status(OLD.status) IS DISTINCT FROM 'cancelled'
       AND (EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_postings_215 p WHERE p.mo_id = OLD.id)
            OR EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipts_215 r WHERE r.mo_id = OLD.id)) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_CANCEL_AFTER_POSTING';
    END IF;
    -- The status machine (an earlier BEFORE trigger) stamps completed_date when an order is cancelled.
    IF v_cols AND public.normalize_mo_status(NEW.status) IS NOT DISTINCT FROM 'cancelled' AND OLD.completed_date IS NULL
       AND (NEW.completed_quantity, NEW.scrap_quantity, NEW.total_cost, NEW.unit_cost)
           IS NOT DISTINCT FROM (OLD.completed_quantity, OLD.scrap_quantity, OLD.total_cost, OLD.unit_cost) THEN
      v_cols := false;
    END IF;
  ELSE
    v_cols := COALESCE(NEW.completed_quantity, 0) <> 0 OR COALESCE(NEW.scrap_quantity, 0) <> 0
              OR COALESCE(NEW.total_cost, 0) <> 0 OR COALESCE(NEW.unit_cost, 0) <> 0
              OR (NEW.completed_date IS NOT NULL AND public.normalize_mo_status(NEW.status) IS DISTINCT FROM 'cancelled');
  END IF;
  IF (v_new_done OR v_cols) AND NOT v_marker THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_DONE_REQUIRES_COMPLETION_215';
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_done_guard_215() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_manufacturing_orders_done_guard_215
  BEFORE INSERT OR UPDATE OR DELETE ON public.manufacturing_orders
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_done_guard_215();
CREATE TRIGGER zz_manufacturing_orders_done_guard_215_truncate
  BEFORE TRUNCATE ON public.manufacturing_orders
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.mfg_done_guard_215();
ALTER TABLE public.manufacturing_orders ENABLE ALWAYS TRIGGER zz_manufacturing_orders_done_guard_215;
ALTER TABLE public.manufacturing_orders ENABLE ALWAYS TRIGGER zz_manufacturing_orders_done_guard_215_truncate;

-- Second layer, at COMMIT: a row touched in the transaction that is `done` at COMMIT and was not done before needs a
-- completion row of this transaction (a later BEFORE trigger that rewrites the status cannot pass, path 15).
CREATE FUNCTION wardah_internal.mfg_done_commit_check_215()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_status text;
BEGIN
  SELECT m.status INTO v_status FROM public.manufacturing_orders m WHERE m.id = NEW.id;
  IF NOT FOUND OR public.normalize_mo_status(v_status) IS DISTINCT FROM 'done' THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'UPDATE' AND public.normalize_mo_status(OLD.status) IS NOT DISTINCT FROM 'done' THEN
    RETURN NULL;
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_completions_215 c
             WHERE c.mo_id = NEW.id AND c.xact = pg_catalog.pg_current_xact_id()) THEN
    RETURN NULL;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_DONE_REQUIRES_COMPLETION_215: commit';
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_done_commit_check_215() FROM PUBLIC, anon, authenticated, service_role;
-- Queued only for a row that becomes done (the check re-reads the row at commit, so this is the same rule without an
-- event for every other order update; an ordinary update leaves no pending event that would block a later ALTER TABLE).
CREATE CONSTRAINT TRIGGER zz_manufacturing_orders_done_commit_215
  AFTER INSERT OR UPDATE ON public.manufacturing_orders
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (public.normalize_mo_status(NEW.status) IS NOT DISTINCT FROM 'done')
  EXECUTE FUNCTION wardah_internal.mfg_done_commit_check_215();
ALTER TABLE public.manufacturing_orders ENABLE ALWAYS TRIGGER zz_manufacturing_orders_done_commit_215;

-- A 209 calculation reaches `posted` only with its 215 posting row written in the same transaction.
CREATE FUNCTION wardah_internal.mfg_calc_posted_requires_215()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  IF NEW.state = 'posted' AND OLD.state IS DISTINCT FROM 'posted'
     AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_postings_215 p
                     WHERE p.calc_id = NEW.id AND p.xact = pg_catalog.pg_current_xact_id()) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_POSTED_REQUIRES_POSTING_215';
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_calc_posted_requires_215() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_mfg_stage_cost_calcs_209_posted_requires_215
  BEFORE UPDATE ON wardah_internal.mfg_stage_cost_calcs_209
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_calc_posted_requires_215();
ALTER TABLE wardah_internal.mfg_stage_cost_calcs_209 ENABLE ALWAYS TRIGGER zz_mfg_stage_cost_calcs_209_posted_requires_215;

-- stage_costs (K8, s6): a 215 row is written only with its posting row of the same transaction and never changed;
-- historical rows stay as they are.
CREATE FUNCTION wardah_internal.mfg_stage_costs_guard_215()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    IF EXISTS (SELECT 1 FROM public.stage_costs s WHERE s.calc_id IS NOT NULL) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COSTS_POSTED_ROW_IMMUTABLE';
    END IF;
    RETURN NULL;
  END IF;
  IF TG_OP IN ('UPDATE', 'DELETE') AND (OLD.calc_id IS NOT NULL OR OLD.posting_id IS NOT NULL) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COSTS_POSTED_ROW_IMMUTABLE';
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  IF (NEW.calc_id IS NOT NULL OR NEW.posting_id IS NOT NULL OR NEW.stage_id IS NOT NULL OR NEW.period_start IS NOT NULL)
     AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_postings_215 p
                     WHERE p.id = NEW.posting_id AND p.calc_id = NEW.calc_id AND p.xact = pg_catalog.pg_current_xact_id()) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STAGE_COSTS_ROW_REQUIRES_POSTING_215';
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.mfg_stage_costs_guard_215() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_stage_costs_posted_rows_immutable_215
  BEFORE INSERT OR UPDATE OR DELETE ON public.stage_costs
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_stage_costs_guard_215();
CREATE TRIGGER zz_stage_costs_posted_rows_immutable_215_truncate
  BEFORE TRUNCATE ON public.stage_costs
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.mfg_stage_costs_guard_215();
ALTER TABLE public.stage_costs ENABLE ALWAYS TRIGGER zz_stage_costs_posted_rows_immutable_215;
ALTER TABLE public.stage_costs ENABLE ALWAYS TRIGGER zz_stage_costs_posted_rows_immutable_215_truncate;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.stage_costs FROM anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 9. FG receipt policy (K5-3, design §4.3): rules travel with a 205 version draft and are copied into the version by
--    the 205 approval itself (an AFTER INSERT trigger on the version), so approval stays the one 205 path. The order's
--    pin is written at the 204 pin event (an AFTER INSERT trigger on mo_cost_policy_pins). Orders pinned before 215
--    (or under a version without rules) take a late pin, once, by the policy approver, from the version the order was
--    pinned to in 204 (never today's).
-- ---------------------------------------------------------------------------
-- Validates a rules array: [{level, ref_id, option, sources}], one company row, no duplicate (level, ref), each ref of
-- the organization, and no immediate_provisional before 217.
CREATE FUNCTION wardah_internal.mfg_fg_rules_validate_215(p_org uuid, p_rules jsonb)
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_r jsonb;
  v_level text;
  v_ref uuid;
  v_opt text;
  v_seen text[] := '{}';
  v_company integer := 0;
BEGIN
  IF p_rules IS NULL OR jsonb_typeof(p_rules) <> 'array' OR jsonb_array_length(p_rules) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: an array of rules is required';
  END IF;
  FOR v_r IN SELECT x FROM jsonb_array_elements(p_rules) x LOOP
    IF jsonb_typeof(v_r) <> 'object'
       OR EXISTS (SELECT 1 FROM jsonb_object_keys(v_r) k WHERE k NOT IN ('level', 'ref_id', 'option', 'sources')) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: unknown key';
    END IF;
    v_level := v_r->>'level';
    v_opt := v_r->>'option';
    IF v_level IS NULL OR v_level NOT IN ('item', 'item_category', 'company') THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: level';
    END IF;
    IF v_opt IS NULL OR v_opt NOT IN ('on_completion', 'on_period_costing', 'immediate_provisional') THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: option';
    END IF;
    IF v_opt = 'immediate_provisional' THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_OPTION_NOT_AVAILABLE: immediate_provisional';
    END IF;
    IF v_r ? 'sources' AND v_r->'sources' <> '[]'::jsonb AND v_r->'sources' <> 'null'::jsonb THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: sources only for immediate_provisional';
    END IF;
    BEGIN
      v_ref := NULLIF(v_r->>'ref_id', '')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: ref_id';
    END;
    IF (v_level = 'company') <> (v_ref IS NULL) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: ref_id and level';
    END IF;
    IF v_level = 'company' THEN
      v_company := v_company + 1;
    ELSIF v_level = 'item' AND NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = v_ref AND p.org_id = p_org)
          AND NOT EXISTS (SELECT 1 FROM public.items i WHERE i.id = v_ref AND i.org_id = p_org) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: item not in organization';
    ELSIF v_level = 'item_category' AND NOT EXISTS (SELECT 1 FROM public.categories c WHERE c.id = v_ref AND c.org_id = p_org) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: category not in organization';
    END IF;
    IF (v_level || ':' || COALESCE(v_ref::text, '')) = ANY (v_seen) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_RULES_INVALID: duplicate rule';
    END IF;
    v_seen := v_seen || (v_level || ':' || COALESCE(v_ref::text, ''));
  END LOOP;
  IF v_company <> 1 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_COMPANY_DEFAULT_REQUIRED';
  END IF;
END
$fn$;

-- Review 5, P1-1: the approval fingerprint of a version draft with FG receipt rules: the 205 fingerprint
-- md5([payload, expected latest version]) extended by the rules, so the rules are part of what the approver approves.
CREATE FUNCTION wardah_internal.mfg_fg_draft_hash_215(p_payload jsonb, p_expected integer, p_rules jsonb)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $fn$
  SELECT pg_catalog.md5(pg_catalog.jsonb_build_array(p_payload, p_expected, p_rules)::text)
$fn$;

-- Attaches the FG receipt rules to a pending 205 version draft: once per draft, by its author (the 205 approval then
-- keeps separation of duties: the approver is another person and approves the draft with its rules).
CREATE FUNCTION public.rpc_set_mfg_fg_receipt_rules_215(p_org_id uuid, p_draft_id uuid, p_rules jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_uid uuid := auth.uid();
  v_d wardah_internal.mfg_cost_policy_drafts_205;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT wardah_internal.manufacturing_settings_can_update_201(p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_SETTINGS_UPDATE_DENIED';
  END IF;
  SELECT * INTO v_d FROM wardah_internal.mfg_cost_policy_drafts_205 d WHERE d.id = p_draft_id AND d.org_id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'MFG_COST_POLICY_DRAFT_NOT_FOUND';
  END IF;
  IF v_d.kind <> 'version' OR v_d.status <> 'draft' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_DRAFT_NOT_PENDING';
  END IF;
  IF v_d.created_by IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_FG_POLICY_DRAFT_AUTHOR_ONLY';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipt_draft_rules_215 r WHERE r.draft_id = p_draft_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_RULES_ALREADY_SET';
  END IF;
  PERFORM wardah_internal.mfg_fg_rules_validate_215(p_org_id, p_rules);
  INSERT INTO wardah_internal.mfg_fg_receipt_draft_rules_215 (draft_id, org_id, rules, created_by)
  VALUES (p_draft_id, p_org_id, p_rules, v_uid);
  -- Review 5, P1-1: the rules change the draft: a new revision and fingerprint (the 205 guard accepts exactly +1 with a
  -- changed fingerprint), so an approval of the revision read before the rules is refused
  -- (COST_POLICY_DRAFT_REVISION_CONFLICT).
  UPDATE wardah_internal.mfg_cost_policy_drafts_205
  SET payload_hash = wardah_internal.mfg_fg_draft_hash_215(v_d.payload, v_d.expected_latest_version_no, p_rules),
      revision = v_d.revision + 1, updated_at = now()
  WHERE id = p_draft_id;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, v_uid, 'manufacturing.fg_receipt_rules.set', 'mfg_cost_policy_draft', p_draft_id::text,
          jsonb_build_object('rules', p_rules), jsonb_build_object('migration', '215', 'draft_revision', v_d.revision + 1));
  RETURN jsonb_build_object('draft_id', p_draft_id, 'rules', p_rules, 'revision', v_d.revision + 1);
END
$fn$;

-- Review 5, P1-1: a later 205 edit of a draft with rules keeps the rules in its fingerprint (the 205 edit computes
-- the 205 fingerprint; this trigger runs after the 205 guard, which has already required revision + 1).
CREATE FUNCTION wardah_internal.mfg_fg_draft_hash_keep_215()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_rules jsonb;
BEGIN
  IF OLD.status = 'draft' AND NEW.status = 'draft' THEN
    SELECT r.rules INTO v_rules FROM wardah_internal.mfg_fg_receipt_draft_rules_215 r WHERE r.draft_id = NEW.id;
    IF FOUND THEN
      NEW.payload_hash := wardah_internal.mfg_fg_draft_hash_215(NEW.payload, NEW.expected_latest_version_no, v_rules);
    END IF;
  END IF;
  RETURN NEW;
END
$fn$;
CREATE TRIGGER zz_mfg_cost_policy_drafts_fg_hash_215
  BEFORE UPDATE ON wardah_internal.mfg_cost_policy_drafts_205
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_fg_draft_hash_keep_215();
ALTER TABLE wardah_internal.mfg_cost_policy_drafts_205 ENABLE ALWAYS TRIGGER zz_mfg_cost_policy_drafts_fg_hash_215;

-- Owner review 6 (1): what the approver approves, readable through one authorized RPC. Returns the draft's revision,
-- its approval fingerprint (the 205 payload_hash, which covers the rules: review 5, P1-1) and the rules exactly as
-- attached, read from the same row in one snapshot; once approved, the version and the rules copied into it. The 205
-- approval takes the revision read here (p_expected_revision): rules attached after this read change the revision, so
-- that approval is refused (COST_POLICY_DRAFT_REVISION_CONFLICT). Readers: the same as rpc_get_mfg_cost_policy_205
-- (cost policy readers and approvers).
CREATE FUNCTION public.rpc_get_mfg_fg_receipt_rules_215(p_org_id uuid, p_draft_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_d wardah_internal.mfg_cost_policy_drafts_205;
  v_rules jsonb;
  v_version wardah_internal.mfg_cost_policy_versions;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT (wardah_internal.mfg_cost_policy_can_read_204(p_org_id)
          OR COALESCE(public.has_permission(auth.uid(), p_org_id, 'manufacturing.cost_policy.approve'), false)) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MANUFACTURING_SETTINGS_READ_DENIED';
  END IF;
  SELECT * INTO v_d FROM wardah_internal.mfg_cost_policy_drafts_205 d WHERE d.id = p_draft_id AND d.org_id = p_org_id;
  IF NOT FOUND OR v_d.kind <> 'version' THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'MFG_COST_POLICY_DRAFT_NOT_FOUND';
  END IF;
  SELECT r.rules INTO v_rules FROM wardah_internal.mfg_fg_receipt_draft_rules_215 r WHERE r.draft_id = v_d.id;
  IF v_d.result_version_id IS NOT NULL THEN
    SELECT * INTO v_version FROM wardah_internal.mfg_cost_policy_versions v WHERE v.id = v_d.result_version_id;
  END IF;
  RETURN jsonb_build_object(
    'draft_id', v_d.id,
    'status', v_d.status,
    'revision', v_d.revision,
    'approval_fingerprint', v_d.payload_hash,
    'rules', v_rules,
    -- true when the fingerprint is the one of this payload with these rules: the rules shown are the rules approved
    'rules_in_fingerprint', v_rules IS NOT NULL
      AND v_d.payload_hash = wardah_internal.mfg_fg_draft_hash_215(v_d.payload, v_d.expected_latest_version_no, v_rules),
    'policy_version_id', v_version.id,
    'version_no', v_version.version_no,
    'version_rules', CASE WHEN v_version.id IS NULL THEN NULL ELSE COALESCE((
      SELECT jsonb_agg(jsonb_build_object('level', x.level, 'ref_id', x.ref_id, 'option', x.option)
                       ORDER BY CASE x.level WHEN 'company' THEN 0 WHEN 'item_category' THEN 1 ELSE 2 END, x.ref_id)
      FROM wardah_internal.mfg_fg_receipt_rules_215 x WHERE x.policy_version_id = v_version.id), '[]'::jsonb) END);
END
$fn$;

-- Owner review 6 (2): the replay contract of the 205 draft creation once rules are attached. A replay is the same
-- request: same key, same author, a version draft, and the same create content (payload and expected latest version)
-- as the draft's own. It is compared with the draft's payload, not with payload_hash, because attaching rules changes
-- payload_hash (review 5, P1-1) but not what the create request carried. A replay returns the existing draft with
-- its current revision and state, creates nothing and writes no audit row; the attached rules stay as they are. A
-- request whose content differs from the draft's payload (also after a 205 edit) stays COST_POLICY_IDEMPOTENCY_CONFLICT.
-- Without rules the comparison is the 205 one (payload_hash = md5([payload, expected])). The rest of the body is 205's.
CREATE OR REPLACE FUNCTION public.rpc_create_mfg_cost_policy_draft_205(
  p_org_id uuid, p_draft jsonb, p_expected_latest_version_no integer, p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_hash text;
  v_existing wardah_internal.mfg_cost_policy_drafts_205%ROWTYPE;
  v_latest_no integer;
  v_id uuid;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT wardah_internal.manufacturing_settings_can_update_201(p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MANUFACTURING_SETTINGS_UPDATE_DENIED';
  END IF;
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'COST_POLICY_IDEMPOTENCY_KEY_REQUIRED';
  END IF;
  IF jsonb_typeof(p_draft) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'COST_POLICY_INVALID';
  END IF;
  v_hash := md5(jsonb_build_array(p_draft, p_expected_latest_version_no)::text);
  SELECT * INTO v_existing FROM wardah_internal.mfg_cost_policy_drafts_205
  WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF md5(jsonb_build_array(v_existing.payload, v_existing.expected_latest_version_no)::text) <> v_hash
       OR v_existing.kind <> 'version' OR v_existing.created_by <> auth.uid() THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'COST_POLICY_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN jsonb_build_object('draft_id', v_existing.id, 'status', v_existing.status, 'revision', v_existing.revision, 'replayed', true,
      'fg_receipt_rules_attached', EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipt_draft_rules_215 r WHERE r.draft_id = v_existing.id));
  END IF;
  SELECT COALESCE(max(version_no), 0) INTO v_latest_no
  FROM wardah_internal.mfg_cost_policy_versions WHERE org_id = p_org_id;
  IF p_expected_latest_version_no IS NULL OR p_expected_latest_version_no <> v_latest_no THEN
    RAISE EXCEPTION 'COST_POLICY_VERSION_CONFLICT: latest=%', v_latest_no;
  END IF;
  PERFORM wardah_internal.mfg_cost_policy_draft_v_205(p_org_id, p_draft);
  INSERT INTO wardah_internal.mfg_cost_policy_drafts_205
    (org_id, kind, payload, payload_hash, expected_latest_version_no, idempotency_key, created_by)
  VALUES (p_org_id, 'version', p_draft, v_hash, p_expected_latest_version_no, p_idempotency_key, auth.uid())
  ON CONFLICT (org_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    -- A concurrent call with the same key committed first (the insert waited for it): a replay if it
    -- is the same request, a conflict otherwise.
    SELECT * INTO v_existing FROM wardah_internal.mfg_cost_policy_drafts_205
    WHERE org_id = p_org_id AND idempotency_key = p_idempotency_key;
    IF NOT FOUND OR md5(jsonb_build_array(v_existing.payload, v_existing.expected_latest_version_no)::text) <> v_hash
       OR v_existing.kind <> 'version' OR v_existing.created_by <> auth.uid() THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'COST_POLICY_IDEMPOTENCY_CONFLICT';
    END IF;
    RETURN jsonb_build_object('draft_id', v_existing.id, 'status', v_existing.status, 'revision', v_existing.revision, 'replayed', true,
      'fg_receipt_rules_attached', EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipt_draft_rules_215 r WHERE r.draft_id = v_existing.id));
  END IF;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'manufacturing.cost_policy.draft_create', 'mfg_cost_policy_draft', v_id::text,
          NULL, p_draft, jsonb_build_object('source', 'rpc_create_mfg_cost_policy_draft_205', 'migration', 205,
                                            'idempotency_key', p_idempotency_key));
  RETURN jsonb_build_object('draft_id', v_id, 'status', 'draft', 'revision', 1, 'replayed', false);
END
$fn$;
REVOKE ALL ON FUNCTION public.rpc_create_mfg_cost_policy_draft_205(uuid, jsonb, integer, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_create_mfg_cost_policy_draft_205(uuid, jsonb, integer, uuid) TO authenticated;

-- The 205 approval inserts the version with idempotency_key = the draft id. Rules attached to that draft become the
-- version's rules in the same transaction; a refusal rolls the approval back.
CREATE FUNCTION wardah_internal.mfg_fg_rules_on_version_215()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_rules jsonb;
  v_r jsonb;
  v_payload jsonb;
  v_expected integer;
BEGIN
  SELECT r.rules INTO v_rules FROM wardah_internal.mfg_fg_receipt_draft_rules_215 r
  WHERE r.draft_id = NEW.idempotency_key AND r.org_id = NEW.org_id;
  IF NOT FOUND THEN
    -- Review 5, P2: every version created after 215 carries its rules, with one company rule. Versions without rules
    -- are only those recorded in mfg_fg_historical_versions_215 when 215 was applied.
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_COMPANY_DEFAULT_REQUIRED',
      DETAIL = 'a cost policy version created after 215 needs its FG receipt rules (rpc_set_mfg_fg_receipt_rules_215)';
  END IF;
  -- Review 5, P1-1: the version is approved with the fingerprint that includes these rules.
  SELECT d.payload, d.expected_latest_version_no INTO v_payload, v_expected
  FROM wardah_internal.mfg_cost_policy_drafts_205 d WHERE d.id = NEW.idempotency_key AND d.org_id = NEW.org_id;
  IF NOT FOUND OR NEW.payload_hash IS DISTINCT FROM wardah_internal.mfg_fg_draft_hash_215(v_payload, v_expected, v_rules) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_RULES_NOT_IN_APPROVED_REVISION';
  END IF;
  PERFORM wardah_internal.mfg_fg_rules_validate_215(NEW.org_id, v_rules);
  FOR v_r IN SELECT x FROM jsonb_array_elements(v_rules) x LOOP
    INSERT INTO wardah_internal.mfg_fg_receipt_rules_215 (policy_version_id, org_id, level, ref_id, option)
    VALUES (NEW.id, NEW.org_id, v_r->>'level', NULLIF(v_r->>'ref_id', '')::uuid, v_r->>'option');
  END LOOP;
  RETURN NULL;
END
$fn$;
CREATE TRIGGER zz_mfg_cost_policy_versions_fg_rules_215
  AFTER INSERT ON wardah_internal.mfg_cost_policy_versions
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_fg_rules_on_version_215();
ALTER TABLE wardah_internal.mfg_cost_policy_versions ENABLE ALWAYS TRIGGER zz_mfg_cost_policy_versions_fg_rules_215;

-- The most specific rule of a version for an order's finished good: item > item_category > company.
-- Codex review of 58401406 (P2): an order carries two identities, its item (manufacturing_orders.item_id) and its stock
-- product (product_id), which may differ (196 create_order maps one to the other). An item rule matches either identity,
-- and an item_category rule matches the category of either. If two rules of the same level match with different
-- options the order is refused (MFG_FG_POLICY_RULE_AMBIGUOUS) rather than one picked silently; with one option the
-- rule of the order's item identity is the one recorded.
CREATE FUNCTION wardah_internal.mfg_fg_rule_for_mo_215(p_version uuid, p_mo uuid)
RETURNS wardah_internal.mfg_fg_receipt_rules_215
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_item uuid;
  v_product uuid;
  v_ids uuid[];
  v_cats uuid[];
  v_rule wardah_internal.mfg_fg_receipt_rules_215;
BEGIN
  SELECT m.item_id, m.product_id INTO v_item, v_product FROM public.manufacturing_orders m WHERE m.id = p_mo;
  v_ids := array_remove(ARRAY[v_item, v_product], NULL);
  SELECT COALESCE(array_agg(DISTINCT c), '{}') INTO v_cats
  FROM (SELECT p.category_id AS c FROM public.products p WHERE p.id = ANY (v_ids)
        UNION ALL
        SELECT i.category_id FROM public.items i WHERE i.id = ANY (v_ids)) x
  WHERE c IS NOT NULL;
  IF (SELECT count(DISTINCT r.option) FROM wardah_internal.mfg_fg_receipt_rules_215 r
      WHERE r.policy_version_id = p_version AND r.level = 'item' AND r.ref_id = ANY (v_ids)) > 1 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_RULE_AMBIGUOUS: item',
      DETAIL = 'the order''s item and product each have an item rule with a different option';
  END IF;
  SELECT r.* INTO v_rule FROM wardah_internal.mfg_fg_receipt_rules_215 r
  WHERE r.policy_version_id = p_version AND r.level = 'item' AND r.ref_id = ANY (v_ids)
  ORDER BY (r.ref_id IS NOT DISTINCT FROM v_item) DESC, r.id
  LIMIT 1;
  IF FOUND THEN
    RETURN v_rule;
  END IF;
  IF (SELECT count(DISTINCT r.option) FROM wardah_internal.mfg_fg_receipt_rules_215 r
      WHERE r.policy_version_id = p_version AND r.level = 'item_category' AND r.ref_id = ANY (v_cats)) > 1 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_RULE_AMBIGUOUS: item_category',
      DETAIL = 'the categories of the order''s item and product have rules with different options';
  END IF;
  SELECT r.* INTO v_rule FROM wardah_internal.mfg_fg_receipt_rules_215 r
  WHERE r.policy_version_id = p_version AND r.level = 'item_category' AND r.ref_id = ANY (v_cats)
  ORDER BY (r.ref_id IS NOT DISTINCT FROM (SELECT i.category_id FROM public.items i WHERE i.id = v_item)) DESC, r.id
  LIMIT 1;
  IF FOUND THEN
    RETURN v_rule;
  END IF;
  SELECT r.* INTO v_rule FROM wardah_internal.mfg_fg_receipt_rules_215 r
  WHERE r.policy_version_id = p_version AND r.level = 'company'
  LIMIT 1;
  RETURN v_rule;
END
$fn$;

-- At the 204 pin event itself: the order takes the most specific rule of the version it is pinned to.
CREATE FUNCTION wardah_internal.mfg_fg_pin_on_cost_pin_215()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_rule wardah_internal.mfg_fg_receipt_rules_215;
BEGIN
  v_rule := wardah_internal.mfg_fg_rule_for_mo_215(NEW.policy_version_id, NEW.mo_id);
  IF v_rule.id IS NULL THEN
    -- a historical version (before 215) without rules: the order needs a late pin (readiness lists it)
    IF EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_historical_versions_215 h WHERE h.policy_version_id = NEW.policy_version_id) THEN
      RETURN NULL;
    END IF;
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_VERSION_WITHOUT_RULES';
  END IF;
  INSERT INTO wardah_internal.mo_fg_receipt_pins_215 (mo_id, org_id, option, sources, policy_version_id, rule_id,
                                                      pin_source, pinned_on, pinned_by)
  VALUES (NEW.mo_id, NEW.org_id, v_rule.option, v_rule.sources, NEW.policy_version_id, v_rule.id,
          'pin_event', NEW.pinned_on, NEW.pinned_by);
  RETURN NULL;
END
$fn$;
CREATE TRIGGER zz_mo_cost_policy_pins_fg_pin_215
  AFTER INSERT ON wardah_internal.mo_cost_policy_pins
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_fg_pin_on_cost_pin_215();
ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE ALWAYS TRIGGER zz_mo_cost_policy_pins_fg_pin_215;

-- The late pin (§4.3): once per order, by the policy approver, with a reason and an audit row; from the version the
-- order was pinned to in 204. A version with rules decides the option (an explicit one must agree); a version without
-- rules needs an explicit option (on_completion or on_period_costing).
CREATE FUNCTION public.rpc_pin_mo_fg_receipt_policy_215(p_org_id uuid, p_mo_id uuid, p_option text, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_uid uuid := auth.uid();
  v_cost wardah_internal.mo_cost_policy_pins;
  v_rule wardah_internal.mfg_fg_receipt_rules_215;
  v_opt text;
  v_status text;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT COALESCE(public.has_permission(v_uid, p_org_id, 'manufacturing.cost_policy.approve'), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_COST_POLICY_APPROVE_DENIED';
  END IF;
  IF wardah_internal.mfg_text_norm_213(p_reason) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_PIN_REASON_REQUIRED';
  END IF;
  SELECT m.status INTO v_status FROM public.manufacturing_orders m WHERE m.id = p_mo_id AND m.org_id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'MO_NOT_FOUND';
  END IF;
  IF public.normalize_mo_status(v_status) IN ('done', 'cancelled') THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_ORDER_ALREADY_DONE';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mo_fg_receipt_pins_215 p WHERE p.mo_id = p_mo_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_PIN_EXISTS';
  END IF;
  SELECT * INTO v_cost FROM wardah_internal.mo_cost_policy_pins c WHERE c.mo_id = p_mo_id AND c.org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_COST_POLICY_PIN_MISSING';
  END IF;
  v_rule := wardah_internal.mfg_fg_rule_for_mo_215(v_cost.policy_version_id, p_mo_id);
  IF v_rule.id IS NOT NULL THEN
    IF p_option IS NOT NULL AND p_option IS DISTINCT FROM v_rule.option THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_OPTION_CONFLICTS_WITH_VERSION: ' || v_rule.option;
    END IF;
    v_opt := v_rule.option;
  ELSE
    -- Review 5, P2: the explicit option is the historical exception only (a version recorded before 215).
    IF NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_historical_versions_215 h WHERE h.policy_version_id = v_cost.policy_version_id) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_VERSION_WITHOUT_RULES';
    END IF;
    IF p_option IS NULL OR p_option NOT IN ('on_completion', 'on_period_costing', 'immediate_provisional') THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_POLICY_OPTION_REQUIRED';
    END IF;
    IF p_option = 'immediate_provisional' THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_POLICY_OPTION_NOT_AVAILABLE: immediate_provisional';
    END IF;
    v_opt := p_option;
  END IF;
  INSERT INTO wardah_internal.mo_fg_receipt_pins_215 (mo_id, org_id, option, policy_version_id, rule_id, pin_source,
                                                      pinned_on, pinned_by, reason)
  VALUES (p_mo_id, p_org_id, v_opt, v_cost.policy_version_id, v_rule.id, 'late_pin', v_cost.pinned_on, v_uid,
          wardah_internal.mfg_text_norm_213(p_reason));
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, v_uid, 'manufacturing.fg_receipt_policy.late_pin', 'manufacturing_order', p_mo_id::text,
          jsonb_build_object('option', v_opt, 'policy_version_id', v_cost.policy_version_id, 'rule_id', v_rule.id,
                             'pinned_on', v_cost.pinned_on),
          jsonb_build_object('migration', '215', 'reason', wardah_internal.mfg_text_norm_213(p_reason)));
  RETURN jsonb_build_object('mo_id', p_mo_id, 'option', v_opt, 'policy_version_id', v_cost.policy_version_id,
                            'pin_source', 'late_pin', 'pinned_on', v_cost.pinned_on);
END
$fn$;

-- ---------------------------------------------------------------------------
-- 10. FG warehouse (K7): same organization, active, with an inventory account; a change before any receipt needs a
--     reason and is audited; after the first receipt MFG_FG_WAREHOUSE_LOCKED (also held by the done guard trigger).
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.rpc_set_mo_fg_warehouse_215(p_org_id uuid, p_mo_id uuid, p_warehouse_id uuid, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_uid uuid := auth.uid();
  v_old uuid;
  v_status text;
  v_wh public.warehouses;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT COALESCE(public.has_permission(v_uid, p_org_id, 'manufacturing.orders.update'), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_ORDER_UPDATE_DENIED';
  END IF;
  SELECT m.fg_warehouse_id, m.status INTO v_old, v_status FROM public.manufacturing_orders m
  WHERE m.id = p_mo_id AND m.org_id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'MO_NOT_FOUND';
  END IF;
  IF public.normalize_mo_status(v_status) IN ('done', 'cancelled') THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_DONE_ORDER_IMMUTABLE';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipts_215 r WHERE r.mo_id = p_mo_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_WAREHOUSE_LOCKED';
  END IF;
  SELECT * INTO v_wh FROM public.warehouses w WHERE w.id = p_warehouse_id AND w.org_id = p_org_id AND w.is_active IS NOT FALSE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MFG_FG_WAREHOUSE_REQUIRED';
  END IF;
  IF v_wh.inventory_account_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_ACCOUNT_REQUIRED: ' || v_wh.id::text;
  END IF;
  IF v_old IS NOT DISTINCT FROM p_warehouse_id THEN
    RETURN jsonb_build_object('mo_id', p_mo_id, 'fg_warehouse_id', p_warehouse_id, 'changed', false);
  END IF;
  IF v_old IS NOT NULL AND wardah_internal.mfg_text_norm_213(p_reason) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'MFG_FG_WAREHOUSE_CHANGE_REASON_REQUIRED';
  END IF;
  UPDATE public.manufacturing_orders SET fg_warehouse_id = p_warehouse_id WHERE id = p_mo_id;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
  VALUES (p_org_id, v_uid, 'manufacturing.order.fg_warehouse.set', 'manufacturing_order', p_mo_id::text,
          jsonb_build_object('fg_warehouse_id', v_old), jsonb_build_object('fg_warehouse_id', p_warehouse_id),
          jsonb_build_object('migration', '215', 'reason', wardah_internal.mfg_text_norm_213(p_reason)));
  RETURN jsonb_build_object('mo_id', p_mo_id, 'fg_warehouse_id', p_warehouse_id, 'changed', true);
END
$fn$;

-- ---------------------------------------------------------------------------
-- 11. Readiness (design §8): read only, no repair. Orders already done when 215 was installed are recorded once
--     (information, no backfill); a done order not in that list and without a completion row is a blocker.
-- ---------------------------------------------------------------------------
CREATE TABLE wardah_internal.mfg_legacy_done_orders_215 (
  mo_id uuid PRIMARY KEY REFERENCES public.manufacturing_orders(id),
  org_id uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO wardah_internal.mfg_legacy_done_orders_215 (mo_id, org_id)
SELECT m.id, m.org_id FROM public.manufacturing_orders m WHERE public.normalize_mo_status(m.status) = 'done';
REVOKE ALL ON wardah_internal.mfg_legacy_done_orders_215 FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER mfg_legacy_done_orders_215_append_only
  BEFORE INSERT OR UPDATE OR DELETE ON wardah_internal.mfg_legacy_done_orders_215
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.mfg_append_only_215();
CREATE TRIGGER mfg_legacy_done_orders_215_append_only_truncate
  BEFORE TRUNCATE ON wardah_internal.mfg_legacy_done_orders_215
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.mfg_append_only_215();
ALTER TABLE wardah_internal.mfg_legacy_done_orders_215 ENABLE ALWAYS TRIGGER mfg_legacy_done_orders_215_append_only;
ALTER TABLE wardah_internal.mfg_legacy_done_orders_215 ENABLE ALWAYS TRIGGER mfg_legacy_done_orders_215_append_only_truncate;

CREATE FUNCTION wardah_internal.mfg_completion_readiness_215(p_org uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_items jsonb := '[]'::jsonb;
  v_codes text[];
  v_n bigint;
  v_ids jsonb;
  v_has_cut boolean;
  v_mode text;
  v_pin uuid;
  v_cur uuid;
  v_gap bigint;
BEGIN
  -- the 214 transition
  v_has_cut := EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214 c WHERE c.org_id = p_org);
  v_mode := CASE WHEN EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_gates_214 g WHERE g.org_id = p_org)
                 THEN wardah_internal.inventory_gl_mode_214(p_org) END;
  IF NOT v_has_cut OR v_mode IS DISTINCT FROM 'p2' THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_POSTING_REQUIRES_INVENTORY_CUTOVER', 'kind', 'blocker',
                                             'mode', v_mode, 'cutover', v_has_cut);
  END IF;
  -- mappings (§4.6), seed 77 included
  v_codes := wardah_internal.mfg_posting_mapping_check_215(p_org, NULL);
  IF cardinality(v_codes) > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_POSTING_MAPPINGS', 'kind', 'blocker', 'detail', to_jsonb(v_codes));
  END IF;
  -- WIP account pin
  SELECT p.account_id INTO v_pin FROM wardah_internal.mfg_wip_account_pin_215 p WHERE p.org_id = p_org;
  v_cur := wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE');
  IF v_pin IS NOT NULL AND v_pin IS DISTINCT FROM v_cur THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_WIP_ACCOUNT_CHANGED', 'kind', 'blocker',
                                             'pinned', v_pin, 'current', v_cur);
  END IF;
  -- done guards enabled ALWAYS
  SELECT count(*) INTO v_n FROM pg_catalog.pg_trigger t
  WHERE t.tgrelid = 'public.manufacturing_orders'::regclass
    AND t.tgname IN ('zz_manufacturing_orders_done_guard_215', 'zz_manufacturing_orders_done_guard_215_truncate',
                     'zz_manufacturing_orders_done_commit_215')
    AND t.tgenabled = 'A';
  IF v_n <> 3 THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_DONE_GUARD_NOT_ENABLED', 'kind', 'blocker', 'enabled', v_n);
  END IF;
  -- done orders after 215 without a completion row (n4)
  SELECT count(*), COALESCE(jsonb_agg(m.id), '[]') INTO v_n, v_ids FROM public.manufacturing_orders m
  WHERE m.org_id = p_org AND public.normalize_mo_status(m.status) = 'done'
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_legacy_done_orders_215 l WHERE l.mo_id = m.id)
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_completions_215 c WHERE c.mo_id = m.id);
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_DONE_WITHOUT_COMPLETION', 'kind', 'blocker', 'count', v_n, 'orders', v_ids);
  END IF;
  -- open orders: FG warehouse, warehouse account, receipt policy pin
  SELECT count(*), COALESCE(jsonb_agg(m.id), '[]') INTO v_n, v_ids FROM public.manufacturing_orders m
  WHERE m.org_id = p_org AND public.normalize_mo_status(m.status) NOT IN ('done', 'cancelled')
    AND (m.fg_warehouse_id IS NULL
         OR NOT EXISTS (SELECT 1 FROM public.warehouses w WHERE w.id = m.fg_warehouse_id AND w.org_id = p_org
                          AND w.is_active IS NOT FALSE AND w.inventory_account_id IS NOT NULL));
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_FG_WAREHOUSE_REQUIRED', 'kind', 'blocker_for_receipt', 'count', v_n, 'orders', v_ids);
  END IF;
  SELECT count(*), COALESCE(jsonb_agg(m.id), '[]') INTO v_n, v_ids FROM public.manufacturing_orders m
  WHERE m.org_id = p_org AND public.normalize_mo_status(m.status) NOT IN ('done', 'cancelled')
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.mo_fg_receipt_pins_215 p WHERE p.mo_id = m.id);
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_FG_POLICY_PIN_MISSING', 'kind', 'blocker_for_last_stage', 'count', v_n, 'orders', v_ids);
  END IF;
  SELECT count(*) INTO v_n FROM wardah_internal.mfg_cost_policy_versions v
  WHERE v.org_id = p_org AND v.withdrawn_at IS NULL
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_receipt_rules_215 r WHERE r.policy_version_id = v.id)
    AND EXISTS (SELECT 1 FROM wardah_internal.mfg_fg_historical_versions_215 h WHERE h.policy_version_id = v.id);
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_FG_POLICY_VERSION_WITHOUT_RULES', 'kind', 'info', 'count', v_n);
  END IF;
  -- approved calculations not yet posted, and their periods without an accounting period (information; M4 refuses)
  SELECT count(*) INTO v_n FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.org_id = p_org AND c.state = 'approved';
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'STAGE_COST_APPROVED_UNPOSTED', 'kind', 'info', 'count', v_n);
  END IF;
  SELECT count(DISTINCT c.period_start) INTO v_n FROM wardah_internal.mfg_stage_cost_calcs_209 c
  WHERE c.org_id = p_org AND c.state = 'approved'
    AND NOT EXISTS (SELECT 1 FROM public.accounting_periods a WHERE a.org_id = p_org
                      AND (c.period_start + interval '1 month' - interval '1 day')::date BETWEEN a.start_date AND a.end_date);
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'ACCOUNTING_PERIOD_UNDEFINED', 'kind', 'info', 'periods', v_n);
  END IF;
  -- M6 effects, cost and quantity apart (§4.9.1)
  SELECT count(*) INTO v_n FROM wardah_internal.mfg_closed_order_late_effects_213 e
  WHERE e.org_id = p_org AND e.status = 'open' AND wardah_internal.mfg_late_effect_kind_215(e.entry_kind, e.entry_id) = 'cost';
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_CLOSED_ORDER_EFFECTS_OPEN', 'kind', 'info', 'count', v_n);
  END IF;
  SELECT count(*) INTO v_n FROM wardah_internal.mfg_closed_order_late_effects_213 e
  WHERE e.org_id = p_org AND e.status = 'open' AND wardah_internal.mfg_late_effect_kind_215(e.entry_kind, e.entry_id) = 'quantity';
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_LATE_QUANTITY_ON_DONE_ORDER_OPEN', 'kind', 'info', 'count', v_n);
  END IF;
  -- per (order, stage) reconciliation and the WIP control (after the cutover only)
  IF v_has_cut THEN
    SELECT count(*), COALESCE(jsonb_agg(jsonb_build_object('mo_id', x.mo_id, 'stage_id', x.stage_id,
             'subledger', round(x.subledger_cents / 100.0, 2), 'engine', round(x.engine_cents / 100.0, 2))), '[]')
    INTO v_n, v_ids
    FROM (SELECT m.id AS mo_id, r.* FROM public.manufacturing_orders m
          CROSS JOIN LATERAL wardah_internal.mfg_stage_recon_215(p_org, m.id) r
          WHERE m.org_id = p_org
            AND (EXISTS (SELECT 1 FROM wardah_internal.mfg_wip_stage_ledger_215 l WHERE l.mo_id = m.id)
                 OR EXISTS (SELECT 1 FROM public.stage_wip_log w WHERE w.mo_id = m.id))) x
    WHERE x.subledger_cents <> x.engine_cents;
    IF v_n > 0 THEN
      v_items := v_items || jsonb_build_object('code', 'MFG_WIP_STAGE_RECON_MISMATCH', 'kind', 'blocker', 'count', v_n, 'stages', v_ids);
    END IF;
    IF v_cur IS NOT NULL THEN
      v_gap := wardah_internal.mfg_wip_control_gap_215(p_org);
      IF v_gap <> 0 THEN
        v_items := v_items || jsonb_build_object('code', 'MFG_WIP_RECON_UNEXPLAINED', 'kind', 'blocker',
                                                 'difference', round(v_gap / 100.0, 2));
      END IF;
    END IF;
  END IF;
  -- history, information only (golden rule: no backfill)
  SELECT count(*) INTO v_n FROM wardah_internal.mfg_legacy_done_orders_215 l WHERE l.org_id = p_org;
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'MFG_LEGACY_DONE_ORDERS', 'kind', 'info', 'count', v_n);
  END IF;
  SELECT count(*) INTO v_n FROM public.stage_costs s WHERE s.org_id = p_org AND s.calc_id IS NULL;
  IF v_n > 0 THEN
    v_items := v_items || jsonb_build_object('code', 'STAGE_COSTS_LEGACY_ROWS', 'kind', 'info', 'count', v_n);
  END IF;
  RETURN jsonb_build_object('org_id', p_org, 'items', v_items,
    'blocking', EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) i WHERE i->>'kind' = 'blocker'));
END
$fn$;

CREATE FUNCTION public.rpc_mfg_completion_readiness_215(p_org_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT (COALESCE(public.has_permission(auth.uid(), p_org_id, 'manufacturing.settings.read'), false)
          OR wardah_internal.mfg_has_explicit_215(p_org_id, 'manufacturing.costing.post')) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_COMPLETION_READINESS_DENIED';
  END IF;
  RETURN wardah_internal.mfg_completion_readiness_215(p_org_id);
END
$fn$;

-- Read of one order: pin, warehouse, postings, receipts, completion and the per-stage reconciliation.
CREATE FUNCTION public.rpc_get_mo_completion_215(p_org_id uuid, p_mo_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_mo public.manufacturing_orders;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  IF NOT COALESCE(public.has_permission(auth.uid(), p_org_id, 'manufacturing.orders.read'), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'MFG_ORDER_READ_DENIED';
  END IF;
  SELECT * INTO v_mo FROM public.manufacturing_orders m WHERE m.id = p_mo_id AND m.org_id = p_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'MO_NOT_FOUND';
  END IF;
  RETURN jsonb_build_object(
    'mo_id', v_mo.id, 'status', public.normalize_mo_status(v_mo.status), 'fg_warehouse_id', v_mo.fg_warehouse_id,
    'pin', (SELECT to_jsonb(p) - 'org_id' FROM wardah_internal.mo_fg_receipt_pins_215 p WHERE p.mo_id = p_mo_id),
    'postings', COALESCE((SELECT jsonb_agg(jsonb_build_object('calc_id', p.calc_id, 'stage_id', p.stage_id,
                  'period_start', p.period_start, 'entry_id', p.entry_id, 'entry_date', p.entry_date,
                  'receipt_id', p.receipt_id, 'units_completed', p.units_completed,
                  'output', round(p.output_cents / 100.0, 2)) ORDER BY p.posted_at)
                FROM wardah_internal.mfg_stage_cost_postings_215 p WHERE p.mo_id = p_mo_id), '[]'),
    'receipts', COALESCE((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'kind', r.kind, 'units', r.units,
                  'amount', round(r.amount_cents / 100.0, 2), 'warehouse_id', r.warehouse_id, 'sle_id', r.sle_id,
                  'journal_id', r.journal_id, 'posted_on', r.posted_on) ORDER BY r.created_at)
                FROM wardah_internal.mfg_fg_receipts_215 r WHERE r.mo_id = p_mo_id), '[]'),
    'completion', (SELECT to_jsonb(c) - 'org_id' - 'xact' FROM wardah_internal.mfg_completions_215 c WHERE c.mo_id = p_mo_id),
    'stages', COALESCE((SELECT jsonb_agg(jsonb_build_object('stage_id', x.stage_id, 'seq', x.seq, 'is_last', x.is_last,
                  'subledger', round(x.subledger_cents / 100.0, 2), 'engine', round(x.engine_cents / 100.0, 2),
                  'material_unposted', round(x.material_unposted_cents / 100.0, 2),
                  'ending_wip', round(x.ending_wip_cents / 100.0, 2), 'output_held', round(x.output_held_cents / 100.0, 2))
                  ORDER BY x.seq)
                FROM wardah_internal.mfg_stage_recon_215(p_org_id, p_mo_id) x), '[]'));
END
$fn$;

-- ---------------------------------------------------------------------------
-- 12. §4.14 item 5: the WIP section of inventory_gl_recon_p2_214 becomes the stage subledger identity (material at D
--     + the 215 stage ledger rows dated up to D); the rest of the body is kept verbatim (anchored edit). The keys stay
--     (account_id, subledger, gl, difference) and two are added (material, stage_ledger).
--     rpc_subledger_gl_reconciliation is NOT replaced (pinned in the preflight and the postflight).
-- ---------------------------------------------------------------------------
SELECT pg_temp.m215_edit('wardah_internal.inventory_gl_recon_p2_214(uuid,date)', 'RECON',
  ARRAY[
    E'  v_all boolean;\nBEGIN\n',
    E'  -- WIP at D:',
    E'  SELECT jsonb_build_object(''account_id'', v_wip_acc, ''subledger'', (SELECT COALESCE(sum(v), 0) FROM logs),\n           ''gl'', led.ledger, ''difference'', led.ledger - (SELECT COALESCE(sum(v), 0) FROM logs))\n  INTO v_wip FROM led;'
  ],
  ARRAY[
    E'  v_all boolean;\n  v_stage_215 numeric;  -- M215: the stage subledger rows (labor, overhead, abnormal, variance, receipts) dated up to D\nBEGIN\n',
    E'  v_stage_215 := COALESCE((SELECT sum(r.amount_cents) FROM wardah_internal.mfg_wip_stage_ledger_215 r\n                            WHERE r.org_id = p_org AND r.entry_date <= p_as_of), 0) / 100.0;\n  -- WIP at D:',
    E'  SELECT jsonb_build_object(''account_id'', v_wip_acc,\n           ''material'', (SELECT COALESCE(sum(v), 0) FROM logs), ''stage_ledger'', v_stage_215,\n           ''subledger'', (SELECT COALESCE(sum(v), 0) FROM logs) + v_stage_215,\n           ''gl'', led.ledger, ''difference'', led.ledger - ((SELECT COALESCE(sum(v), 0) FROM logs) + v_stage_215))\n  INTO v_wip FROM led;'
  ]);

-- ---------------------------------------------------------------------------
-- 13. Privileges: every internal 215 function is closed to clients; the RPCs are for authenticated only.
-- ---------------------------------------------------------------------------
-- Explicit, one statement per function (no procedural ACL change, so the definer-guard scanner can replay them).
REVOKE ALL ON FUNCTION wardah_internal.mfg_append_only_215() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_assert_recon_215(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_calc_posted_requires_215() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_completion_readiness_215(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_done_commit_check_215() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_done_guard_215() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_event_account_215(uuid,text,uuid,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_pin_on_cost_pin_215() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_receipt_check_215(uuid,uuid,uuid,uuid,uuid,numeric,uuid[],uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_receipt_doc_units_215(uuid[]) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_receipt_write_sle_215(uuid,uuid,uuid,uuid,numeric,numeric,date,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_receive_215(uuid,uuid,text,uuid[],bigint,text,uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_rule_for_mo_215(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_rules_on_version_215() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_rules_validate_215(uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_draft_hash_215(jsonb,integer,jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_fg_draft_hash_keep_215() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_has_explicit_215(uuid,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_idem_record_215(uuid,text,text,uuid,text,jsonb,jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_idem_replay_215(uuid,text,text,uuid,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_late_effect_kind_215(text,uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_mo_last_stage_215(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_mo_stages_215(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_non_inventory_date_215(uuid,date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_post_calc_core_215(uuid,uuid,numeric) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_post_entry_215(uuid,date,text,text,text,text,jsonb,text,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_posting_mapping_check_215(uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_release_gate_marker_215(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_settle_closed_effect_215(uuid,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_stage_costs_guard_215() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_stage_recon_215(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_uncosted_entries_215(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.mfg_wip_control_gap_215(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.rpc_complete_manufacturing_order_215(uuid,uuid,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_complete_manufacturing_order_215(uuid,uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_get_mo_completion_215(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_get_mo_completion_215(uuid,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_mfg_completion_readiness_215(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_mfg_completion_readiness_215(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_pin_mo_fg_receipt_policy_215(uuid,uuid,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_pin_mo_fg_receipt_policy_215(uuid,uuid,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_post_mo_period_215(uuid,uuid,date,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_post_mo_period_215(uuid,uuid,date,text) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_post_stage_cost_215(uuid,uuid,text,numeric) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_post_stage_cost_215(uuid,uuid,text,numeric) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_set_mfg_fg_receipt_rules_215(uuid,uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_set_mfg_fg_receipt_rules_215(uuid,uuid,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_get_mfg_fg_receipt_rules_215(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_get_mfg_fg_receipt_rules_215(uuid,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_set_mo_fg_warehouse_215(uuid,uuid,uuid,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_set_mo_fg_warehouse_215(uuid,uuid,uuid,text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 14. Postflight.
-- ---------------------------------------------------------------------------
DO $do$
DECLARE
  v_n int;
BEGIN
  -- 214 objects that 215 must not replace
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = 'public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])'::regprocedure))
       <> '5427c7dd98eb324d6c33f2420b6f1680' THEN
    RAISE EXCEPTION 'M215_POSTFLIGHT_SUBLEDGER_RECON_CHANGED';
  END IF;
  IF (SELECT pg_get_constraintdef(c.oid) FROM pg_constraint c
      WHERE c.conname = 'inventory_gl_system_entries_214_source_check')
     NOT LIKE '%mfg_stage_posting%mfg_fg_receipt%' THEN
    RAISE EXCEPTION 'M215_POSTFLIGHT_REGISTRY_CHECK';
  END IF;
  -- RPCs: authenticated only
  SELECT count(*) INTO v_n FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname ~ '^rpc_.*_215$'
    AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('service_role', p.oid, 'EXECUTE')
         OR NOT has_function_privilege('authenticated', p.oid, 'EXECUTE'));
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'M215_POSTFLIGHT_RPC_GRANTS (% functions)', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'wardah_internal' AND p.proname ~ '_215$'
    AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE')
         OR has_function_privilege('service_role', p.oid, 'EXECUTE'));
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'M215_POSTFLIGHT_INTERNAL_GRANTS (% functions)', v_n;
  END IF;
  -- the done guards and the posted-calc trigger, ENABLE ALWAYS
  SELECT count(*) INTO v_n FROM pg_trigger t
  WHERE t.tgname IN ('zz_manufacturing_orders_done_guard_215', 'zz_manufacturing_orders_done_guard_215_truncate',
                     'zz_manufacturing_orders_done_commit_215', 'zz_mfg_stage_cost_calcs_209_posted_requires_215',
                     'zz_stage_costs_posted_rows_immutable_215', 'zz_stage_costs_posted_rows_immutable_215_truncate',
                     'zz_mfg_cost_policy_versions_fg_rules_215', 'zz_mo_cost_policy_pins_fg_pin_215',
                     'zz_mfg_cost_policy_drafts_fg_hash_215', 'mfg_fg_historical_versions_215_no_insert')
    AND t.tgenabled = 'A';
  IF v_n <> 10 THEN
    RAISE EXCEPTION 'M215_POSTFLIGHT_TRIGGERS (% of 10 enabled always)', v_n;
  END IF;
  -- stage_costs closed to clients
  IF has_table_privilege('authenticated', 'public.stage_costs', 'INSERT')
     OR has_table_privilege('authenticated', 'public.stage_costs', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.stage_costs', 'DELETE') THEN
    RAISE EXCEPTION 'M215_POSTFLIGHT_STAGE_COSTS_WRITABLE';
  END IF;
  -- the 214 cutover report counts every 215 stock writer as converted (it holds the gate itself)
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_unconverted_writers_214() w WHERE w ~ '_215\(') THEN
    RAISE EXCEPTION 'M215_POSTFLIGHT_UNCONVERTED_WRITER';
  END IF;
  -- keys
  IF (SELECT count(*) FROM permissions WHERE permission_key IN ('manufacturing.costing.post', 'manufacturing.orders.complete')) <> 2 THEN
    RAISE EXCEPTION 'M215_POSTFLIGHT_PERMISSIONS';
  END IF;
END
$do$;
