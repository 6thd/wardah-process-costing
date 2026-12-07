-- 214: Material issue GL posting under the P2 rounding rule; organization gate and inventory accounting cutover;
-- warehouse inventory account remap; rounding-account year close; retirement of the legacy completion posting.
--
-- Decisions: OPEN-212-3 decision paper (docs/db/ROUNDING_POLICY_212_3_DECISION_PAPER.md, P2 + t1-t10, owner final
-- approval 2026-12-06, merged as 27c32c0c) and the approved M214 design docs/db/ISSUE_GL_POSTING_214_DESIGN.md (owner
-- approval 2026-12-06 at 70a5d125: s1-s7 option (a), reviews 1-4). Runbook: docs/db/ISSUE_GL_POSTING_214_RUNBOOK.md.
--
-- Before 214 (after 213): a material issue, return or automatic issue moves stock and WIP and writes no journal entry;
-- one movement value lives at three precisions (SLE 4dp, cost_material 6dp, GL 2dp); the outgoing helper rounds the
-- bin value on its own (GREATEST(prev - cogs, 0)); returns and reversals rebuild the value from value / quantity.
--
-- After 214:
--   1. t2/t4 (design §4.1): the outgoing helper writes svd = -round(qty x prev_value / prev_qty, 4) (the full quantity
--      takes the full value) and bin = prev + svd; the incoming helper writes svd = round(qty x rate, 4) and
--      bin = prev + svd; a value-based incoming helper (wardah_apply_stock_incoming_value_214) writes round(value, 4).
--   2. t3 (§4.2): cost_material and the 207 movement value receive -svd as stored; a return is cumulative per original
--      issue (the completing return takes the remainder exactly); a backflush reversal returns its original value.
--   3. Organization gate (§4.7.1): one row per organization; every converted writer takes it FOR SHARE as its first lock
--      and reads the posting mode after it ('none' before the cutover row exists, 'p2' after). The cutover takes it
--      FOR UPDATE. After the cutover a stock or WIP write without the gate in the same transaction is refused
--      (INVENTORY_GL_GATE_NOT_HELD).
--   4. P2 posting (§4.3): in mode p2 each SLE row gets gl_amount = round(value after, 2) - round(value before, 2) and the
--      warehouse's account in force (gl_account_id, immutable); each touched WIP row contributes
--      round(cost_material after, 2) - round(before, 2); the gap goes to the ROUNDING_DIFFERENCE account; one posted
--      entry per writer call, in its transaction; the period is checked before any write even when every line rounds
--      to zero. In mode none nothing is posted and no new period check applies.
--   5. Rounding account year close (§4.4): append-only event registry, close / reopen RPCs with explicit keys, a shared
--      registered period-end poster, a narrow registry-bound exception in trg_gl_entries_period_guard, forgery and
--      entry-shape guards, and the empty engine hook rounding_year_engine_gate_214.
--   6. Side paths closed: update_warehouse_gl_mapping refuses an inventory account change; direct writes to the two
--      warehouse account sources are refused outside the remap RPC; rpc_complete_manufacturing_order is retired (0A000).
--   7. Remap RPC (§4.6), zero-tolerance reconciliation (§4.8), cutover report and cutover RPC (§4.7): section 8.
--      The cutover is refused CUTOVER_WRITERS_NOT_CONVERTED until the t10-b writers migration (s2): in 214 no
--      organization can reach mode p2 through the RPC.
--
-- Replaced function bodies (each pinned by md5(prosrc) from a Fresh DB through 213; textual edits keep owner, ACL,
-- SECURITY DEFINER and search_path):
--   public.wardah_apply_stock_outgoing (8 and 9 arguments)        t2
--   public.wardah_apply_stock_incoming (9 and 10 arguments)       t2
--   public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)       gate, P2 entry per event
--   wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)       gate, value reversal, P2 entry per record
--   public.rpc_return_material_issue_207(...)                     gate, cumulative value, value incoming, P2 entry
--   public.rpc_transition_production_entry_206(...)               gate first on every approval (the auto-issue path:
--                                                                 calendar, order and record locks come after it)
--   public.rpc_set_gl_event_mapping(...)                          ROUNDING_DIFFERENCE: one P&L account
--   public.update_warehouse_gl_mapping(uuid x 7)                  inventory account change refused, not swallowed
--   public.rpc_complete_manufacturing_order(jsonb)                retired (0A000 LEGACY_COMPLETION_RETIRED_214)
--   public.trg_gl_entries_period_guard()                          registry-bound exception for rounding year entries
--   public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])  zero-tolerance P2 form (section 8)
--   public.create_role_from_template(uuid,uuid,character varying,uuid)  four explicit keys out of wildcard expansion
-- Pinned and unchanged: assert_period_open, rpc_create_journal_entry, mfg_issue_capture_manual_207 and
-- mfg_issue_wip_add_207 (t3 reaches them through the helper's returned 'cogs', now the stored 4dp value).
-- No data change: no existing row is rewritten (SLE gl columns stay NULL on history); no grant to any client role
-- except EXECUTE on the new client RPCs, each guarded.
-- Transaction: runner-owned; apply with psql --single-transaction.
SET LOCAL lock_timeout = '10s';

DO $preflight$
DECLARE
  v_pin record;
BEGIN
  IF to_regclass('wardah_internal.inventory_gl_gates_214') IS NOT NULL
     OR to_regprocedure('wardah_internal.inventory_gl_post_p2_214(uuid,text,text,text,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'M214_ALREADY_APPLIED';
  END IF;
  IF to_regprocedure('wardah_internal.mfg_text_norm_213(text)') IS NULL
     OR to_regprocedure('wardah_internal.org_local_date_212(uuid,timestamp with time zone)') IS NULL
     OR to_regclass('wardah_internal.mfg_issue_movements_207') IS NULL THEN
    RAISE EXCEPTION 'M214_REQUIRES_213';
  END IF;
  FOR v_pin IN SELECT * FROM (VALUES
    ('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)', '952a6211a8dd7c77f499c2d8128666b7', 'OUTGOING_8'),
    ('public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)', '01a5b618ac2dcbfc9293c851611a13d2', 'OUTGOING_9'),
    ('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)', '31fb0f0e73f8a750ce2bc83aaac9aaff', 'INCOMING_9'),
    ('public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)', 'd546f42c9018c6d4e17f42188226bf27', 'INCOMING_10'),
    ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', 'b60f2ec24e05aae8134f0d1bdca9b1a7', 'CONSUME'),
    ('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)', 'a5c0635e16c919aa1486d499d9ab0b59', 'BACKFLUSH'),
    ('public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)', 'cc2e82558badf7eea44f8515c5adc84f', 'RETURN'),
    ('public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)', '4ae3448264254a873450f39a9f23984d', 'TRANSITION'),
    ('wardah_internal.mfg_issue_capture_manual_207()', '55c427b135627cdb7961d09d7dc02923', 'CAPTURE'),
    ('wardah_internal.mfg_issue_wip_add_207(uuid,numeric)', 'd2f9ac9e6f54ab1f5b2bee803e732de2', 'WIP_ADD'),
    ('public.rpc_set_gl_event_mapping(uuid,text,text,text,text,text,boolean)', '68a55461e73a5829728b45f430d4db59', 'SET_MAPPING'),
    ('public.update_warehouse_gl_mapping(uuid,uuid,uuid,uuid,uuid,uuid,uuid)', 'ce98d4ebd0559424cf9c27e25da93788', 'WAREHOUSE_MAPPING'),
    ('public.rpc_complete_manufacturing_order(jsonb)', '1a07935ca8a1dcf40841ac13f3ad223a', 'LEGACY_COMPLETION'),
    ('public.trg_gl_entries_period_guard()', 'f8b8dee12e7087f6575422063adbb921', 'PERIOD_GUARD'),
    ('public.assert_period_open(uuid,date)', '0ebc3215e2f69ea1d9b3aff99cd64d8a', 'ASSERT_PERIOD_OPEN'),
    ('public.rpc_create_journal_entry(jsonb)', 'e7b43a41768475b457580a216cd18ea7', 'CREATE_JOURNAL_ENTRY'),
    ('public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])', 'ebe53575df0bda1c4cb78e3aa320e9f1', 'RECONCILIATION'),
    ('public.create_role_from_template(uuid,uuid,character varying,uuid)', '2a879b3e5aba8a3b232dd2324e414f7c', 'TEMPLATE')
  ) p(sig, md5, tag) LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_pin.sig)) IS DISTINCT FROM v_pin.md5 THEN
      RAISE EXCEPTION 'M214_FROZEN_%_DRIFT', v_pin.tag;
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM public.gl_event_mappings WHERE event_code = 'ROUNDING_DIFFERENCE') THEN
    RAISE EXCEPTION 'M214_ROUNDING_DIFFERENCE_ROW_UNEXPECTED';
  END IF;
END
$preflight$;

-- Session-local edit helpers (pg_temp; nothing persists). Each anchor must occur exactly the expected number of times
-- in the pinned body; the function is re-created from its own pg_get_functiondef, so owner, ACL, SECURITY DEFINER and
-- search_path stay as they are.
CREATE FUNCTION pg_temp.m214_edit(p_sig text, p_tag text, p_old text[], p_new text[], p_count int[] DEFAULT NULL)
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
    RAISE EXCEPTION 'M214_EDIT_%_MISSING', p_tag;
  END IF;
  v_new := v_src;
  FOR i IN 1 .. cardinality(p_old) LOOP
    v_n := (length(v_new) - length(replace(v_new, p_old[i], ''))) / length(p_old[i]);
    IF v_n <> COALESCE(p_count[i], 1) THEN
      RAISE EXCEPTION 'M214_EDIT_%_ANCHOR_% (found % times)', p_tag, i, v_n;
    END IF;
    v_new := replace(v_new, p_old[i], p_new[i]);
  END LOOP;
  IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M214_EDIT_%_DEFINITION_UNEXPECTED', p_tag;
  END IF;
  EXECUTE replace(v_def, v_src, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(p_sig)) IS DISTINCT FROM v_new THEN
    RAISE EXCEPTION 'M214_EDIT_%_NOT_WRITTEN', p_tag;
  END IF;
END
$fn$;

CREATE FUNCTION pg_temp.m214_set_body(p_sig text, p_tag text, p_body text)
RETURNS void
LANGUAGE plpgsql
AS $fn$
DECLARE
  v_src text;
  v_def text;
BEGIN
  SELECT prosrc, pg_get_functiondef(oid) INTO v_src, v_def FROM pg_proc WHERE oid = to_regprocedure(p_sig);
  IF v_src IS NULL OR (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M214_BODY_%_DEFINITION_UNEXPECTED', p_tag;
  END IF;
  EXECUTE replace(v_def, v_src, p_body);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(p_sig)) IS DISTINCT FROM p_body THEN
    RAISE EXCEPTION 'M214_BODY_%_NOT_WRITTEN', p_tag;
  END IF;
END
$fn$;

-- ---------------------------------------------------------------------------
-- 1. Permission catalog (design §4.11): four explicit-grant keys, outside template wildcard expansion.
-- ---------------------------------------------------------------------------
INSERT INTO public.permissions(module_id,resource,resource_ar,action,action_ar,
  permission_key,description,description_ar)
SELECT m.id,v.resource,v.resource_ar,v.action,v.action_ar,v.key,v.description,v.description_ar
FROM public.modules m JOIN (VALUES
  ('inventory','warehouse_account','حساب مخزون المستودع','remap','تغيير الربط',
   'inventory.warehouse_account.remap',
   'Change the inventory GL account of a warehouse (explicit grant only)',
   'تغيير حساب المخزون في الأستاذ لمستودع (منح صريح فقط)'),
  ('accounting','inventory_cutover','الانتقال المحاسبي للمخزون','execute','تنفيذ',
   'accounting.inventory_cutover.execute',
   'Execute the inventory accounting cutover of an organization (explicit grant only)',
   'تنفيذ الانتقال المحاسبي للمخزون للمؤسسة (منح صريح فقط)'),
  ('accounting','rounding_year','سنة حساب التقريب','close','إقفال',
   'accounting.rounding_year.close',
   'Close the rounding difference account for a fiscal year (explicit grant only)',
   'إقفال حساب فروق التقريب لسنة مالية (منح صريح فقط)'),
  ('accounting','rounding_year','سنة حساب التقريب','reopen','إعادة فتح',
   'accounting.rounding_year.reopen',
   'Reopen the rounding difference account of a closed fiscal year (explicit grant only)',
   'إعادة فتح حساب فروق التقريب لسنة مالية مقفلة (منح صريح فقط)')
) v(module,resource,resource_ar,action,action_ar,key,description,description_ar) ON m.name = v.module;

SELECT pg_temp.m214_edit(
  'public.create_role_from_template(uuid,uuid,character varying,uuid)', 'TEMPLATE',
  ARRAY[E'''accounting.periods.permanent_close'')',
        E'-- Preserve the M175 audit record; M196, M199, M201, M205, M207, M209,\n    -- M210 and M213 only narrow template expansion above.'],
  ARRAY[E'''accounting.periods.permanent_close'',\n                 ''inventory.warehouse_account.remap'',\n                 ''accounting.inventory_cutover.execute'',\n                 ''accounting.rounding_year.close'',\n                 ''accounting.rounding_year.reopen'')',
        E'-- Preserve the M175 audit record; M196, M199, M201, M205, M207, M209,\n    -- M210, M213 and M214 only narrow template expansion above.']);

-- Explicit grant (no Org Admin / Super Admin bypass), the 210 pattern; PERMISSION_DENIED names the key.
CREATE FUNCTION wardah_internal.require_explicit_grant_214(p_org uuid, p_key text)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = ''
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
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'PERMISSION_DENIED: ' || p_key;
  END IF;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.require_explicit_grant_214(uuid,text) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 2. Tables (design §5). All in wardah_internal; no client privileges.
-- ---------------------------------------------------------------------------
ALTER TABLE public.stock_ledger_entries
  ADD COLUMN gl_amount numeric(18,2),
  ADD COLUMN gl_account_id uuid REFERENCES public.gl_accounts(id);
COMMENT ON COLUMN public.stock_ledger_entries.gl_amount IS
  '214 (t6-c): round(stock_value, 2) - round(stock_value - stock_value_difference, 2) of this row, written once by a 214 writer after the cutover; NULL on history and before the cutover.';
COMMENT ON COLUMN public.stock_ledger_entries.gl_account_id IS
  '214 (t6-d): the inventory account of the warehouse in force when the row was posted; never re-routed by a later remap.';

-- 7. Gate (§4.7.1): one row per organization.
CREATE TABLE wardah_internal.inventory_gl_gates_214 (
  org_id uuid PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO wardah_internal.inventory_gl_gates_214(org_id) SELECT id FROM public.organizations;

-- 2. Cutover: one row per organization; its existence is the p2 mode.
CREATE TABLE wardah_internal.inventory_gl_cutover_214 (
  org_id uuid PRIMARY KEY REFERENCES public.organizations(id),
  cutover_date date NOT NULL,
  cutover_seq bigint,
  entry_id uuid REFERENCES public.gl_entries(id),
  report jsonb NOT NULL DEFAULT '{}'::jsonb,
  executed_by uuid,
  idempotency_key text,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- 3. Openings per control account (and WIP), append-only.
CREATE TABLE wardah_internal.inventory_gl_openings_214 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  account_id uuid NOT NULL REFERENCES public.gl_accounts(id),
  role text NOT NULL CHECK (role IN ('inventory', 'wip')),
  opening numeric(18,2) NOT NULL,
  ledger_before numeric(18,2) NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (org_id, account_id)
);

-- 4. Rounding line sources (t6-b).
CREATE TABLE wardah_internal.inventory_gl_rounding_sources_214 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  entry_id uuid NOT NULL REFERENCES public.gl_entries(id),
  amount numeric(18,2) NOT NULL,
  sle_ids uuid[] NOT NULL DEFAULT '{}'::uuid[],
  wip_ids uuid[] NOT NULL DEFAULT '{}'::uuid[],
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX inventory_gl_rounding_sources_214_entry ON wardah_internal.inventory_gl_rounding_sources_214(entry_id);

-- 5. Warehouse account events (§4.6): own sequence, also for an empty warehouse.
CREATE TABLE wardah_internal.warehouse_account_events_214 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  event_seq bigint GENERATED ALWAYS AS IDENTITY UNIQUE,
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id),
  event_date date NOT NULL,
  old_account_id uuid REFERENCES public.gl_accounts(id),
  new_account_id uuid NOT NULL REFERENCES public.gl_accounts(id),
  reclass_entry_id uuid REFERENCES public.gl_entries(id),
  posted boolean NOT NULL,
  idempotency_key text NOT NULL,
  actor uuid,
  reason text NOT NULL,
  -- Codex review of c44b0309: the movement-sequence boundary. A stock-ledger row dated the event's own day is posted
  -- under the new account iff its entry_seq is above this value (taken from the 212 entry_seq sequence under the
  -- remap's locks, as its last step); created_at (now() = transaction start) does not order the two.
  boundary_seq bigint NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (org_id, idempotency_key)
);
CREATE INDEX warehouse_account_events_214_order ON wardah_internal.warehouse_account_events_214(warehouse_id, event_date, event_seq);

-- 6. Owner-approved cutover classifications.
CREATE TABLE wardah_internal.inventory_gl_cutover_classifications_214 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  kind text NOT NULL CHECK (kind IN ('account_residual', 'bin_drift')),
  control_account_id uuid REFERENCES public.gl_accounts(id),
  bin_id uuid,
  amount numeric(18,2) NOT NULL,
  account_id uuid NOT NULL REFERENCES public.gl_accounts(id),
  reason text NOT NULL,
  approved_by uuid,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- 8. Rounding-year events (§4.4 (1)): append-only; state of a year = kind of its last event.
CREATE TABLE wardah_internal.rounding_year_events_214 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  event_seq bigint GENERATED ALWAYS AS IDENTITY UNIQUE,
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  fiscal_year integer NOT NULL,
  cycle_no integer NOT NULL CHECK (cycle_no >= 1),
  kind text NOT NULL CHECK (kind IN ('close', 'reopen')),
  amount numeric(18,2) NOT NULL,
  rounding_account_id uuid REFERENCES public.gl_accounts(id),
  retained_earnings_account_id uuid NOT NULL REFERENCES public.gl_accounts(id),
  entry_id uuid UNIQUE REFERENCES public.gl_entries(id) DEFERRABLE INITIALLY DEFERRED,
  reopens_event_id uuid UNIQUE REFERENCES wardah_internal.rounding_year_events_214(id),
  xact xid8 NOT NULL DEFAULT pg_current_xact_id(),
  source text NOT NULL DEFAULT 'direct' CHECK (source IN ('direct', 'annual_close')),
  annual_close_event_id uuid,
  actor uuid,
  reason text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (org_id, fiscal_year, cycle_no, kind),
  CHECK ((kind = 'reopen') = (reopens_event_id IS NOT NULL)),
  CHECK ((amount = 0) = (entry_id IS NULL)),
  CHECK (amount = 0 OR rounding_account_id IS NOT NULL)
);
CREATE INDEX rounding_year_events_214_year ON wardah_internal.rounding_year_events_214(org_id, fiscal_year, event_seq);

-- Pending P2 sources of the current transaction (consumed by the posting helper before commit).
CREATE TABLE wardah_internal.inventory_gl_pending_214 (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  xact xid8 NOT NULL DEFAULT pg_current_xact_id(),
  org_id uuid NOT NULL,
  kind text NOT NULL CHECK (kind IN ('sle', 'wip')),
  sle_id uuid,
  account_id uuid,
  amount numeric(18,2),
  posting_date date,
  wip_id uuid,
  wip_before numeric,
  CHECK ((kind = 'sle') = (sle_id IS NOT NULL)),
  CHECK ((kind = 'wip') = (wip_id IS NOT NULL))
);
-- 9. System entries on control accounts (review 2026-12-06, item 1): the only proof that an entry carrying a line on
--    an inventory or WIP control account comes from a system movement. Written only by the internal posters, in the
--    transaction that creates the entry (xact), never by a client; reference_type, entry_type and journal_origin are
--    not trusted on their own.
CREATE TABLE wardah_internal.inventory_gl_system_entries_214 (
  entry_id uuid PRIMARY KEY REFERENCES public.gl_entries(id) DEFERRABLE INITIALLY DEFERRED,
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  source text NOT NULL CHECK (source IN ('material_issue', 'warehouse_remap', 'inventory_cutover')),
  source_ref text NOT NULL,
  xact xid8 NOT NULL DEFAULT pg_catalog.pg_current_xact_id(),
  created_at timestamptz NOT NULL DEFAULT now()
);

-- 10. Transaction markers (review 2026-12-06, items 1 and 2): which gate this transaction holds and whether the remap
--     RPC is running in it. Rows, not settings: a client can set any custom setting with set_config, but cannot write
--     this table, so a marker cannot be forged through another SECURITY DEFINER path. Each row is removed by the
--     function that set it before its transaction ends (the poster for 'gate', the remap RPC for both of its own).
CREATE TABLE wardah_internal.inventory_gl_txn_markers_214 (
  xact xid8 NOT NULL DEFAULT pg_catalog.pg_current_xact_id(),
  kind text NOT NULL CHECK (kind IN ('gate', 'remap')),
  org_id uuid NOT NULL,
  PRIMARY KEY (xact, kind, org_id)
);

-- 11. Rounding accounts ever used (review 2026-12-07, rounding close): every account a ROUNDING_DIFFERENCE mapping
--     row has named (written by a trigger on the mapping, before and after each change) and every account a P2 rounding
--     line was posted on (written by the poster). Append-only; read by the year close, the closed-year line guard and
--     the rounding identity, so that a mapping changed from A to B, or deactivated, never takes A out of them.
CREATE TABLE wardah_internal.rounding_accounts_used_214 (
  org_id uuid NOT NULL REFERENCES public.organizations(id),
  account_id uuid NOT NULL REFERENCES public.gl_accounts(id),
  source text NOT NULL CHECK (source IN ('mapping', 'posting')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, account_id)
);

CREATE UNIQUE INDEX inventory_gl_pending_214_wip ON wardah_internal.inventory_gl_pending_214(xact, wip_id) WHERE kind = 'wip';
CREATE INDEX inventory_gl_pending_214_xact ON wardah_internal.inventory_gl_pending_214(xact, org_id);

REVOKE ALL ON wardah_internal.inventory_gl_gates_214, wardah_internal.inventory_gl_cutover_214,
  wardah_internal.inventory_gl_openings_214, wardah_internal.inventory_gl_rounding_sources_214,
  wardah_internal.warehouse_account_events_214, wardah_internal.inventory_gl_cutover_classifications_214,
  wardah_internal.rounding_year_events_214, wardah_internal.inventory_gl_pending_214,
  wardah_internal.inventory_gl_system_entries_214, wardah_internal.inventory_gl_txn_markers_214,
  wardah_internal.rounding_accounts_used_214
  FROM PUBLIC, anon, authenticated, service_role;

-- Append-only guards (registries, openings, cutover, classifications, sources).
CREATE FUNCTION wardah_internal.append_only_guard_214()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $fn$
BEGIN
  IF TG_TABLE_NAME = 'rounding_year_events_214' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_EVENTS_APPEND_ONLY';
  END IF;
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_HISTORY_APPEND_ONLY: ' || TG_TABLE_NAME;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.append_only_guard_214() FROM PUBLIC, anon, authenticated, service_role;
DO $guards$
DECLARE
  v_t text;
BEGIN
  FOREACH v_t IN ARRAY ARRAY['rounding_year_events_214', 'warehouse_account_events_214', 'inventory_gl_openings_214',
                             'inventory_gl_cutover_214', 'inventory_gl_cutover_classifications_214',
                             'inventory_gl_rounding_sources_214', 'inventory_gl_system_entries_214',
                             'rounding_accounts_used_214'] LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE OR DELETE ON wardah_internal.%I FOR EACH ROW '
                   'EXECUTE FUNCTION wardah_internal.append_only_guard_214()', v_t || '_append_only', v_t);
    EXECUTE format('CREATE TRIGGER %I BEFORE TRUNCATE ON wardah_internal.%I FOR EACH STATEMENT '
                   'EXECUTE FUNCTION wardah_internal.append_only_guard_214()', v_t || '_no_truncate', v_t);
  END LOOP;
END
$guards$;

-- New organizations get their gate row.
CREATE FUNCTION wardah_internal.seed_inventory_gl_gate_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  INSERT INTO wardah_internal.inventory_gl_gates_214(org_id) VALUES (NEW.id) ON CONFLICT DO NOTHING;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.seed_inventory_gl_gate_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER seed_inventory_gl_gate_214 AFTER INSERT ON public.organizations
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.seed_inventory_gl_gate_214();

-- ---------------------------------------------------------------------------
-- 3. Gate, mode, period and fiscal-year helpers (internal; no client privileges).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.inventory_gl_mode_214(p_org uuid)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT CASE WHEN EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214 c WHERE c.org_id = p_org)
              THEN 'p2' ELSE 'none' END
$fn$;

-- The gate (§4.7.1): FOR SHARE, first lock of every converted writer; a transaction marker records which
-- organizations' gates this transaction holds (read only by 214 triggers; the helpers that write stock are not
-- executable by clients).
CREATE FUNCTION wardah_internal.inventory_gl_gate_take_214(p_org uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_mode text;
BEGIN
  PERFORM 1 FROM wardah_internal.inventory_gl_gates_214 WHERE org_id = p_org FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_GATE_MISSING';
  END IF;
  v_mode := wardah_internal.inventory_gl_mode_214(p_org);
  IF v_mode = 'p2' THEN  -- only p2 checks the marker; the poster removes it
    INSERT INTO wardah_internal.inventory_gl_txn_markers_214(kind, org_id) VALUES ('gate', p_org) ON CONFLICT DO NOTHING;
  END IF;
  RETURN v_mode;
END
$fn$;

CREATE FUNCTION wardah_internal.inventory_gl_marker_held_214(p_kind text, p_org uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_txn_markers_214 m
                 WHERE m.xact = pg_catalog.pg_current_xact_id() AND m.kind = p_kind AND m.org_id = p_org)
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_marker_held_214(text,uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION wardah_internal.inventory_gl_gate_held_214(p_org uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT wardah_internal.inventory_gl_marker_held_214('gate', p_org)
$fn$;

CREATE FUNCTION wardah_internal.rounding_fy_of_214(p_org uuid, p_date date)
RETURNS integer
LANGUAGE sql
STABLE
SET search_path = ''
AS $fn$
  SELECT CASE WHEN extract(month FROM p_date)::int >= COALESCE(o.fiscal_year_start, 1)
              THEN extract(year FROM p_date)::int ELSE extract(year FROM p_date)::int - 1 END
  FROM public.organizations o WHERE o.id = p_org
$fn$;

CREATE FUNCTION wardah_internal.rounding_fy_start_214(p_org uuid, p_fy integer)
RETURNS date
LANGUAGE sql
STABLE
SET search_path = ''
AS $fn$
  SELECT make_date(p_fy, COALESCE(o.fiscal_year_start, 1), 1) FROM public.organizations o WHERE o.id = p_org
$fn$;

CREATE FUNCTION wardah_internal.rounding_fy_end_214(p_org uuid, p_fy integer)
RETURNS date
LANGUAGE sql
STABLE
SET search_path = ''
AS $fn$
  SELECT (wardah_internal.rounding_fy_start_214(p_org, p_fy) + interval '1 year' - interval '1 day')::date
$fn$;

-- State of a rounding year: kind of its last event (NULL = never closed).
CREATE FUNCTION wardah_internal.rounding_year_state_214(p_org uuid, p_fy integer)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT e.kind FROM wardah_internal.rounding_year_events_214 e
  WHERE e.org_id = p_org AND e.fiscal_year = p_fy
  ORDER BY e.event_seq DESC LIMIT 1
$fn$;

-- One period check for 214 writers (§4.3), independent of journal creation and never fail-open.
CREATE FUNCTION wardah_internal.inventory_gl_assert_period_214(p_org uuid, p_date date)
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_status text;
BEGIN
  SELECT ap.status INTO v_status FROM public.accounting_periods ap
  WHERE ap.org_id = p_org AND p_date BETWEEN ap.start_date AND ap.end_date
  ORDER BY ap.start_date DESC LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ACCOUNTING_PERIOD_UNDEFINED: ' || p_date::text;
  END IF;
  IF v_status <> 'open' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'PERIOD_CLOSED: ' || p_date::text || ' ' || v_status;
  END IF;
  IF wardah_internal.rounding_year_state_214(p_org, wardah_internal.rounding_fy_of_214(p_org, p_date)) = 'close' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_CLOSED: ' || p_date::text;
  END IF;
END
$fn$;

-- First call of every converted writer: the gate, then the mode; in p2 the period of the document date.
CREATE FUNCTION wardah_internal.inventory_gl_writer_begin_214(p_org uuid, p_date date, p_check_period boolean DEFAULT true)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_mode text := wardah_internal.inventory_gl_gate_take_214(p_org);
BEGIN
  IF v_mode = 'p2' AND p_check_period THEN
    PERFORM wardah_internal.inventory_gl_assert_period_214(p_org, p_date);
  END IF;
  RETURN v_mode;
END
$fn$;

-- Account resolution from event mappings (codes) to account ids of the organization.
CREATE FUNCTION wardah_internal.inventory_gl_event_account_214(p_org uuid, p_event text)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT a.id FROM public.gl_event_mappings m
  JOIN public.gl_accounts a ON a.org_id = m.org_id AND a.code = m.debit_account_code
  WHERE m.org_id = p_org AND m.event_code = p_event AND m.work_center_code IS NULL AND m.is_active IS TRUE
  LIMIT 1
$fn$;

-- Review 2026-12-07, P2: every account an internal 214 poster writes a line on must belong to the organization, be
-- active and allow posting, whatever its event mapping says (a mapping may stay active after its account is
-- deactivated). rpc_create_journal_entry does not check this (general gap, separate track); 214 checks it itself before
-- the entry, and holds the account rows FOR SHARE until commit so a concurrent deactivation waits for the posting.
-- NULL is_active / allow_posting read as true, as in the 166 voucher posters.
CREATE FUNCTION wardah_internal.inventory_gl_assert_postable_214(p_org uuid, p_account uuid, p_role text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_a record;
BEGIN
  SELECT a.org_id, a.code, a.is_active, a.allow_posting INTO v_a FROM public.gl_accounts a WHERE a.id = p_account FOR SHARE;
  IF NOT FOUND OR v_a.org_id IS DISTINCT FROM p_org THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE: ' || p_role || ' account ' || COALESCE(p_account::text, 'NULL') || ' missing';
  END IF;
  IF v_a.is_active IS FALSE OR v_a.allow_posting IS FALSE THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'INVENTORY_GL_ACCOUNT_NOT_POSTABLE: ' || p_role || ' account ' || v_a.code
                || CASE WHEN v_a.is_active IS FALSE THEN ' inactive' ELSE ' does not allow posting' END;
  END IF;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_assert_postable_214(uuid,uuid,text) FROM PUBLIC, anon, authenticated, service_role;

-- In-force account of a warehouse at a date (ORDER BY event_date, event_seq; §4.6).
CREATE FUNCTION wardah_internal.warehouse_last_remap_date_214(p_warehouse uuid)
RETURNS date
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT e.event_date FROM wardah_internal.warehouse_account_events_214 e
  WHERE e.warehouse_id = p_warehouse ORDER BY e.event_date DESC, e.event_seq DESC LIMIT 1
$fn$;

REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_mode_214(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_gate_take_214(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_gate_held_214(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.rounding_fy_of_214(uuid,date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.rounding_fy_start_214(uuid,integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.rounding_fy_end_214(uuid,integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.rounding_year_state_214(uuid,integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_assert_period_214(uuid,date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_writer_begin_214(uuid,date,boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_event_account_214(uuid,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.warehouse_last_remap_date_214(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 4. SLE and WIP triggers (§4.3, §4.5): in mode p2 the gate, the cutover date, the warehouse account and its last
--    remap, the period, then gl_amount / gl_account_id and a pending source row; the deferred check refuses a commit
--    with an unposted source (no SLE without its entry).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.inventory_gl_sle_before_insert_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_cut wardah_internal.inventory_gl_cutover_214;
  v_acc uuid;
  v_last date;
  v_remap boolean := wardah_internal.inventory_gl_marker_held_214('remap', NEW.org_id);
BEGIN
  SELECT * INTO v_cut FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = NEW.org_id;
  IF NOT FOUND THEN
    -- Mode none: no posting; the gl columns are written only by 214 writers after the cutover.
    IF NEW.gl_amount IS NOT NULL OR NEW.gl_account_id IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'SLE_GL_FIELDS_IMMUTABLE: written outside a 214 writer';
    END IF;
    RETURN NEW;
  END IF;
  IF NOT wardah_internal.inventory_gl_gate_held_214(NEW.org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_GATE_NOT_HELD';
  END IF;
  IF NEW.posting_date < v_cut.cutover_date THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DATE_BEFORE_CUTOVER: ' || NEW.posting_date::text;
  END IF;
  IF v_remap AND NEW.stock_value_difference = 0 AND NEW.actual_qty = 0 AND NEW.gl_account_id IS NOT NULL THEN
    -- The remap RPC's two zero-value rows carry explicit values; its reclass entry posts them.
    RETURN NEW;
  END IF;
  IF NEW.gl_amount IS NOT NULL OR NEW.gl_account_id IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'SLE_GL_FIELDS_IMMUTABLE: written outside a 214 writer';
  END IF;
  SELECT w.inventory_account_id INTO v_acc FROM public.warehouses w WHERE w.id = NEW.warehouse_id FOR SHARE;
  IF v_acc IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_ACCOUNT_REQUIRED: ' || NEW.warehouse_id::text;
  END IF;
  v_last := wardah_internal.warehouse_last_remap_date_214(NEW.warehouse_id);
  IF v_last IS NOT NULL AND NEW.posting_date < v_last THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DATE_BEFORE_REMAP: ' || NEW.posting_date::text;
  END IF;
  PERFORM wardah_internal.inventory_gl_assert_period_214(NEW.org_id, NEW.posting_date);
  NEW.gl_amount := round(NEW.stock_value, 2) - round(NEW.stock_value - NEW.stock_value_difference, 2);
  NEW.gl_account_id := v_acc;
  INSERT INTO wardah_internal.inventory_gl_pending_214(org_id, kind, sle_id, account_id, amount, posting_date)
  VALUES (NEW.org_id, 'sle', NEW.id, v_acc, NEW.gl_amount, NEW.posting_date);
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_sle_before_insert_214() FROM PUBLIC, anon, authenticated, service_role;
-- After the 212 triggers (zz_*): entry_seq and posting_time are already set.
CREATE TRIGGER zzz_inventory_gl_sle_214 BEFORE INSERT ON public.stock_ledger_entries
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_gl_sle_before_insert_214();

CREATE FUNCTION wardah_internal.sle_gl_fields_immutable_214()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $fn$
BEGIN
  IF NEW.gl_amount IS DISTINCT FROM OLD.gl_amount OR NEW.gl_account_id IS DISTINCT FROM OLD.gl_account_id THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'SLE_GL_FIELDS_IMMUTABLE';
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.sle_gl_fields_immutable_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_sle_gl_fields_immutable_214 BEFORE UPDATE ON public.stock_ledger_entries
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.sle_gl_fields_immutable_214();

CREATE FUNCTION wardah_internal.inventory_gl_wip_before_update_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  IF NEW.cost_material IS NOT DISTINCT FROM OLD.cost_material
     OR wardah_internal.inventory_gl_mode_214(NEW.org_id) = 'none' THEN
    RETURN NEW;
  END IF;
  IF NOT wardah_internal.inventory_gl_gate_held_214(NEW.org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_GATE_NOT_HELD';
  END IF;
  INSERT INTO wardah_internal.inventory_gl_pending_214(org_id, kind, wip_id, wip_before)
  VALUES (NEW.org_id, 'wip', NEW.id, COALESCE(OLD.cost_material, 0))
  ON CONFLICT (xact, wip_id) WHERE kind = 'wip' DO NOTHING;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_wip_before_update_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zzz_inventory_gl_wip_214 BEFORE UPDATE OF cost_material ON public.stage_wip_log
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_gl_wip_before_update_214();

CREATE FUNCTION wardah_internal.inventory_gl_pending_check_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214 p WHERE p.id = NEW.id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_POSTING_MISSING: ' || NEW.kind;
  END IF;
  RETURN NULL;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_pending_check_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE CONSTRAINT TRIGGER inventory_gl_pending_check_214 AFTER INSERT ON wardah_internal.inventory_gl_pending_214
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_gl_pending_check_214();

-- ---------------------------------------------------------------------------
-- 5. P2 posting helper (§4.3): one posted entry per writer call from the pending sources of this transaction.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.inventory_gl_post_p2_214(p_org uuid, p_idempotency_key text, p_reference_type text,
                                                         p_reference_number text, p_description text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_x xid8 := pg_catalog.pg_current_xact_id();
  v_wip_acc uuid;
  v_round_acc uuid;
  v_date date;
  v_lines jsonb := '[]'::jsonb;
  v_sum numeric := 0;
  v_wip numeric := 0;
  v_round numeric;
  v_sle uuid[];
  v_wips uuid[];
  v_r record;
  v_res jsonb;
  v_n int := 0;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214 WHERE xact = v_x AND org_id = p_org) THEN
    DELETE FROM wardah_internal.inventory_gl_txn_markers_214 WHERE xact = v_x AND kind = 'gate' AND org_id = p_org;
    RETURN NULL;
  END IF;
  IF wardah_internal.inventory_gl_mode_214(p_org) <> 'p2' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_MODE_UNEXPECTED';
  END IF;
  v_wip_acc := wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE');
  IF v_wip_acc IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'MATERIAL_ISSUE_MAPPING_MISSING';
  END IF;
  SELECT min(posting_date), COALESCE(array_agg(sle_id ORDER BY id), '{}'::uuid[]) INTO v_date, v_sle
  FROM wardah_internal.inventory_gl_pending_214 WHERE xact = v_x AND org_id = p_org AND kind = 'sle';
  v_date := COALESCE(v_date, wardah_internal.org_local_date_212(p_org, now()));
  FOR v_r IN
    SELECT account_id, sum(amount) AS amount FROM wardah_internal.inventory_gl_pending_214
    WHERE xact = v_x AND org_id = p_org AND kind = 'sle' GROUP BY account_id ORDER BY account_id
  LOOP
    v_sum := v_sum + v_r.amount;
    IF v_r.amount <> 0 THEN
      v_n := v_n + 1;
      v_lines := v_lines || jsonb_build_object('account_id', v_r.account_id,
        'debit', GREATEST(v_r.amount, 0), 'credit', GREATEST(-v_r.amount, 0), 'description', 'inventory');
    END IF;
  END LOOP;
  SELECT COALESCE(sum(round(COALESCE(w.cost_material, 0), 2) - round(p.wip_before, 2)), 0),
         COALESCE(array_agg(p.wip_id ORDER BY p.id), '{}'::uuid[])
  INTO v_wip, v_wips
  FROM wardah_internal.inventory_gl_pending_214 p JOIN public.stage_wip_log w ON w.id = p.wip_id
  WHERE p.xact = v_x AND p.org_id = p_org AND p.kind = 'wip';
  IF v_wip <> 0 THEN
    v_lines := v_lines || jsonb_build_object('account_id', v_wip_acc,
      'debit', GREATEST(v_wip, 0), 'credit', GREATEST(-v_wip, 0), 'description', 'wip');
  END IF;
  v_round := -(v_sum + v_wip);
  IF v_round <> 0 THEN
    v_round_acc := wardah_internal.inventory_gl_event_account_214(p_org, 'ROUNDING_DIFFERENCE');
    IF v_round_acc IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_DIFFERENCE_MAPPING_MISSING';
    END IF;
    v_lines := v_lines || jsonb_build_object('account_id', v_round_acc,
      'debit', GREATEST(v_round, 0), 'credit', GREATEST(-v_round, 0), 'description', 'rounding');
  END IF;
  DELETE FROM wardah_internal.inventory_gl_pending_214 WHERE xact = v_x AND org_id = p_org;
  DELETE FROM wardah_internal.inventory_gl_txn_markers_214 WHERE xact = v_x AND kind = 'gate' AND org_id = p_org;
  IF jsonb_array_length(v_lines) = 0 THEN
    RETURN jsonb_build_object('posted', false, 'reason', 'ALL_LINES_ZERO', 'entry_date', v_date);
  END IF;
  FOR v_r IN SELECT DISTINCT (l->>'account_id')::uuid AS account_id, l->>'description' AS role
             FROM jsonb_array_elements(v_lines) l ORDER BY 1 LOOP
    PERFORM wardah_internal.inventory_gl_assert_postable_214(p_org, v_r.account_id, v_r.role);
  END LOOP;
  v_res := public.rpc_create_journal_entry(jsonb_build_object(
    'org_id', p_org, 'entry_date', v_date, 'idempotency_key', p_idempotency_key,
    'reference_type', p_reference_type, 'reference_number', p_reference_number,
    'description', p_description, 'lines', v_lines, 'auto_post', true));
  IF COALESCE((v_res->>'duplicate')::boolean, false) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_ENTRY_ALREADY_POSTED: ' || p_idempotency_key;
  END IF;
  INSERT INTO wardah_internal.inventory_gl_system_entries_214(entry_id, org_id, source, source_ref)
  VALUES ((v_res->>'entry_id')::uuid, p_org, 'material_issue', p_idempotency_key);
  IF v_round <> 0 THEN
    INSERT INTO wardah_internal.inventory_gl_rounding_sources_214(org_id, entry_id, amount, sle_ids, wip_ids)
    VALUES (p_org, (v_res->>'entry_id')::uuid, v_round, v_sle, v_wips);
    INSERT INTO wardah_internal.rounding_accounts_used_214(org_id, account_id, source)
    VALUES (p_org, v_round_acc, 'posting') ON CONFLICT DO NOTHING;
  END IF;
  RETURN jsonb_build_object('posted', true, 'entry_id', v_res->>'entry_id', 'entry_number', v_res->>'entry_number',
                            'entry_date', v_date, 'rounding', v_round);
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_post_p2_214(uuid,text,text,text,text)
  FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 6. Writers. t2 in the two shared helpers (both overloads), the value incoming helper (t4), and the three issue
--    paths: gate first, P2 entry before the result.
-- ---------------------------------------------------------------------------
DO $outgoing$
DECLARE
  v_sig text;
BEGIN
  FOREACH v_sig IN ARRAY ARRAY['public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)',
                               'public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)'] LOOP
    PERFORM pg_temp.m214_edit(v_sig, 'OUTGOING',
      ARRAY[
        E'  v_cogs numeric := 0;\n',
        E'    v_new_value := GREATEST(v_prev_value - v_cogs, 0);\n    IF v_new_qty = 0 THEN',
        E'    v_cogs := p_qty * v_batch_rate;\n    v_new_value := GREATEST(v_prev_value - v_cogs, 0);',
        E'-v_cogs,',
        E'    ''cogs'', round(v_cogs, 6),'],
      ARRAY[
        E'  v_cogs numeric := 0;\n  v_svd numeric;\n',
        E'    -- 214 (t2): FIFO/LIFO keep their queue cost (the batches taken above, oldest or newest first); only the\n' ||
        E'    -- stored value is rounded once to 4dp, and the full quantity takes the full value; bin = prev + svd.\n' ||
        E'    -- A value that would go below zero is not capped silently (review 2026-12-06, item 5).\n' ||
        E'    IF v_prev_value < 0 OR (v_new_qty > 0 AND round(v_cogs, 4) > v_prev_value) THEN\n' ||
        E'      RAISE EXCEPTION USING ERRCODE = ''23514'', MESSAGE = format(''STOCK_VALUE_NEGATIVE_UNEXPLAINED: value=%s, cost=%s'', v_prev_value, round(v_cogs, 4));\n' ||
        E'    END IF;\n' ||
        E'    v_svd := CASE WHEN v_new_qty = 0 THEN -v_prev_value ELSE -round(v_cogs, 4) END;\n' ||
        E'    v_cogs := -v_svd;\n' ||
        E'    v_new_value := v_prev_value + v_svd;\n    IF v_new_qty = 0 THEN',
        E'    -- 214 (t2): svd = -round(qty x prev_value / prev_qty, 4); the full quantity takes the full value.\n' ||
        E'    IF v_prev_value < 0 THEN\n' ||
        E'      RAISE EXCEPTION USING ERRCODE = ''23514'', MESSAGE = format(''STOCK_VALUE_NEGATIVE_UNEXPLAINED: value=%s, cost=%s'', v_prev_value, round(p_qty * v_prev_value / v_prev_qty, 4));\n' ||
        E'    END IF;\n' ||
        E'    v_svd := CASE WHEN v_new_qty = 0 THEN -v_prev_value ELSE -round(p_qty * v_prev_value / v_prev_qty, 4) END;\n' ||
        E'    v_cogs := -v_svd;\n' ||
        E'    v_new_value := v_prev_value + v_svd;',
        E'v_svd,',
        E'    ''cogs'', v_cogs,\n    ''stock_value_difference'', v_svd,']);
  END LOOP;
END
$outgoing$;

DO $incoming$
DECLARE
  v_sig text;
BEGIN
  FOREACH v_sig IN ARRAY ARRAY['public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)',
                               'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)'] LOOP
    PERFORM pg_temp.m214_edit(v_sig, 'INCOMING',
      ARRAY[
        E'  v_new_value numeric;\n',
        E'    v_new_value := v_prev_value + (p_qty * p_rate);',
        E'v_new_rate, v_new_value, p_qty * p_rate, v_new_queue,',
        E'    ''new_value'', round(v_new_value, 6),'],
      ARRAY[
        E'  v_new_value numeric;\n  v_svd numeric;\n',
        E'    -- 214 (t2): one stored value per movement; bin = prev + svd.\n' ||
        E'    v_svd := round(p_qty * p_rate, 4);\n' ||
        E'    v_new_value := v_prev_value + v_svd;',
        E'v_new_rate, v_new_value, v_svd, v_new_queue,',
        E'    ''new_value'', round(v_new_value, 6),\n    ''stock_value_difference'', v_svd,'],
      ARRAY[1, 1, 2, 1]);
  END LOOP;
END
$incoming$;

-- t4: the value-based incoming helper. Built from the 214 body of the ten-argument incoming helper: the value is
-- written as given (round 4), never rebuilt from value / quantity; the rate is derived only for the queue and the
-- incoming_rate column.
DO $incoming_value$
DECLARE
  v_def text := pg_get_functiondef(
    'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)'::regprocedure);
  v_new text;
  c_head_old CONSTANT text := 'FUNCTION public.wardah_apply_stock_incoming(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_rate numeric,';
  c_head_new CONSTANT text := 'FUNCTION public.wardah_apply_stock_incoming_value_214(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_value numeric,';
  c_decl_old CONSTANT text := E'  c_bin_retry_limit CONSTANT integer := 3;\n';
  c_decl_new CONSTANT text := E'  c_bin_retry_limit CONSTANT integer := 3;\n  p_rate numeric := CASE WHEN p_qty > 0 THEN round(p_value / p_qty, 6) END;\n';
  c_chk_old CONSTANT text := E'    RETURN jsonb_build_object(''applied'', false, ''reason'', ''NO_WAREHOUSE_OR_QTY'');\n  END IF;\n';
  c_chk_new CONSTANT text := E'    RETURN jsonb_build_object(''applied'', false, ''reason'', ''NO_WAREHOUSE_OR_QTY'');\n  END IF;\n' ||
                             E'  IF p_value IS NULL OR p_value < 0 THEN\n    RAISE EXCEPTION ''INVALID_STOCK_IN_VALUE'';\n  END IF;\n';
  c_svd_old CONSTANT text := E'    v_svd := round(p_qty * p_rate, 4);';
  c_svd_new CONSTANT text := E'    v_svd := round(p_value, 4);';
BEGIN
  IF (length(v_def) - length(replace(v_def, c_head_old, ''))) / length(c_head_old) <> 1
     OR (length(v_def) - length(replace(v_def, c_decl_old, ''))) / length(c_decl_old) <> 1
     OR (length(v_def) - length(replace(v_def, c_chk_old, ''))) / length(c_chk_old) <> 1
     OR (length(v_def) - length(replace(v_def, c_svd_old, ''))) / length(c_svd_old) <> 1 THEN
    RAISE EXCEPTION 'M214_EDIT_INCOMING_VALUE_ANCHOR';
  END IF;
  v_new := replace(replace(replace(replace(v_def, c_head_old, c_head_new), c_decl_old, c_decl_new), c_chk_old, c_chk_new),
                   c_svd_old, c_svd_new);
  EXECUTE v_new;
END
$incoming_value$;
REVOKE ALL ON FUNCTION public.wardah_apply_stock_incoming_value_214(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)
  FROM PUBLIC, anon, authenticated, service_role;

-- Manual issue (M192 path): gate before the 206 calendar lock; one P2 entry per event, keyed by the event.
SELECT pg_temp.m214_edit('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)', 'CONSUME',
  ARRAY[
    E'  v_consumption_id uuid; v_ids uuid[]:=''{}''::uuid[]; v_result jsonb;\n',
    E'  PERFORM wardah_internal.mfg_production_lock_org_shared_206(v_org);\n',
    E'  UPDATE wardah_internal.material_issue_events\n    SET consumption_ids=v_ids,result=v_result\n'],
  ARRAY[
    E'  v_consumption_id uuid; v_ids uuid[]:=''{}''::uuid[]; v_result jsonb;\n  v_gl jsonb;\n',
    E'  -- 214 (§4.7.1): the organization gate is the first lock; in mode p2 the period of today is checked first.\n' ||
    E'  PERFORM wardah_internal.inventory_gl_writer_begin_214(v_org,wardah_internal.org_local_date_212(v_org,now()));\n' ||
    E'  PERFORM wardah_internal.mfg_production_lock_org_shared_206(v_org);\n',
    E'  -- 214 (§4.3): one P2 entry for the event, in its transaction (none before the cutover).\n' ||
    E'  v_gl:=wardah_internal.inventory_gl_post_p2_214(v_org,''mfg-issue-214:manual-event:''||p_event_id::text,\n' ||
    E'    ''MATERIAL_ISSUE'',v_mo_number,''Material issue ''||COALESCE(v_mo_number,''''));\n' ||
    E'  IF v_gl IS NOT NULL THEN v_result:=v_result||jsonb_build_object(''gl'',v_gl); END IF;\n' ||
    E'  UPDATE wardah_internal.material_issue_events\n    SET consumption_ids=v_ids,result=v_result\n']);

-- Automatic issue (207): gate at the start of the issue step, the reversal at its original value, one entry per record.
SELECT pg_temp.m214_edit('wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)', 'BACKFLUSH',
  ARRAY[
    E'  v_orig_wips uuid[] := ''{}''::uuid[];\nBEGIN\n',
    E'  v_all := ARRAY(SELECT DISTINCT u FROM unnest(v_bf || v_rev) u ORDER BY u);\n',
    E'    v_stock := public.wardah_apply_stock_incoming(p_org, v_m.stock_product_id, v_m.warehouse_id, v_m.stock_quantity,\n' ||
    E'                 v_m.value / v_m.stock_quantity, ''Material Return''',
    E'  v_result := jsonb_build_object(''record_id'', p_record, ''mode'', ''backflush'', ''allocation_mode'', v_alloc_mode,\n',
    E'    ''released'', v_released,\n    ''stock_movements'''],
  ARRAY[
    E'  v_orig_wips uuid[] := ''{}''::uuid[];\n  v_gl jsonb;\nBEGIN\n' ||
    E'  -- 214 (§4.7.1): the organization gate, before any lock of this step (the approval transaction''s order and\n' ||
    E'  -- record locks precede it; the cutover takes no such lock, so no cycle).\n' ||
    E'  PERFORM wardah_internal.inventory_gl_gate_take_214(p_org);\n',
    E'  -- 214 (§4.3): stock moves follow; in mode p2 the period of today is checked before any of them.\n' ||
    E'  IF wardah_internal.inventory_gl_mode_214(p_org) = ''p2'' THEN\n' ||
    E'    PERFORM wardah_internal.inventory_gl_assert_period_214(p_org, wardah_internal.org_local_date_212(p_org, now()));\n' ||
    E'  END IF;\n' ||
    E'  v_all := ARRAY(SELECT DISTINCT u FROM unnest(v_bf || v_rev) u ORDER BY u);\n',
    E'    -- 214 (t4): the reversal returns the original value as stored, not value / quantity.\n' ||
    E'    v_stock := public.wardah_apply_stock_incoming_value_214(p_org, v_m.stock_product_id, v_m.warehouse_id, v_m.stock_quantity,\n' ||
    E'                 v_m.value, ''Material Return''',
    E'  -- 214 (§4.3): one P2 entry for the record (none before the cutover).\n' ||
    E'  v_gl := wardah_internal.inventory_gl_post_p2_214(p_org, ''mfg-issue-214:backflush:'' || p_record::text,\n' ||
    E'    ''MATERIAL_BACKFLUSH'', v_mo.order_number, ''Automatic material issue '' || COALESCE(v_mo.order_number, ''''));\n' ||
    E'  v_result := jsonb_build_object(''record_id'', p_record, ''mode'', ''backflush'', ''allocation_mode'', v_alloc_mode,\n',
    E'    ''released'', v_released, ''gl'', v_gl,\n    ''stock_movements''']);

-- Return (207): gate before the order lock; cumulative value per original issue; value incoming; one entry.
-- The auto-issue (backflush) runs inside the approval of a production record, after the 206 calendar, order and
-- record locks. The gate must be the first lock of that writer too (§4.7.1, review: lock order), so the approval
-- takes it before any of them. The backflush still takes it again (a no-op re-lock in the same transaction).
SELECT pg_temp.m214_edit('public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)', 'TRANSITION',
  ARRAY[E'  -- 208: the approval reads the 206 calendar (WIP log by local date); calendar lock first, as 206 orders it.\n'],
  ARRAY[E'  -- 214 (§4.7.1): on approval the organization inventory GL gate is the first lock of the transaction.\n' ||
        E'  IF p_action = ''approve'' THEN\n' ||
        E'    PERFORM wardah_internal.inventory_gl_gate_take_214(p_org_id);\n' ||
        E'  END IF;\n' ||
        E'  -- 208: the approval reads the 206 calendar (WIP log by local date); calendar lock first, as 206 orders it.\n'],
  ARRAY[1]);

SELECT pg_temp.m214_edit('public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)', 'RETURN',
  ARRAY[
    E'  v_stock jsonb;\n',
    E'  SELECT order_number INTO v_order_number FROM public.manufacturing_orders\n  WHERE id = v_c.mo_id AND org_id = p_org_id FOR UPDATE;\n',
    E'  v_value := v_qty * v_manual.value / v_manual.stock_quantity;\n',
    E'  v_stock := public.wardah_apply_stock_incoming(p_org_id, v_c.product_id, v_c.warehouse_id, v_qty,\n' ||
    E'               v_manual.value / v_manual.stock_quantity, ''Material Return''',
    E'  RETURN (SELECT to_jsonb(m) - ''idempotency_key'' FROM wardah_internal.mfg_issue_movements_207 m WHERE m.id = v_id)\n' ||
    E'         || jsonb_build_object(''replayed'', false);'],
  ARRAY[
    E'  v_stock jsonb;\n  v_prior_value numeric;\n  v_gl jsonb;\n',
    E'  -- 214 (§4.7.1): the organization gate is the first lock; in mode p2 the period of today is checked first.\n' ||
    E'  PERFORM wardah_internal.inventory_gl_writer_begin_214(p_org_id, wardah_internal.org_local_date_212(p_org_id, now()));\n' ||
    E'  SELECT order_number INTO v_order_number FROM public.manufacturing_orders\n  WHERE id = v_c.mo_id AND org_id = p_org_id FOR UPDATE;\n',
    E'  -- 214 (t3): cumulative per original issue under the WIP and key locks above; the completing return takes the\n' ||
    E'  -- remainder. The value of this return is rounded to 4 places (= its SLE svd): a partial return recorded before\n' ||
    E'  -- 214 holds value x qty / quantity at six places, and the unrounded delta against it could fall just below zero\n' ||
    E'  -- (Codex review of 7faf6fc1); history is never rewritten.\n' ||
    E'  SELECT COALESCE(sum(value), 0) INTO v_prior_value FROM wardah_internal.mfg_issue_movements_207\n' ||
    E'  WHERE material_consumption_id = p_consumption_id AND kind = ''return'';\n' ||
    E'  v_value := round(CASE WHEN v_returned + v_qty = v_manual.stock_quantity THEN v_manual.value\n' ||
    E'                  ELSE round(v_manual.value * (v_returned + v_qty) / v_manual.stock_quantity, 4) END - v_prior_value, 4);\n',
    E'  v_stock := public.wardah_apply_stock_incoming_value_214(p_org_id, v_c.product_id, v_c.warehouse_id, v_qty,\n' ||
    E'               v_value, ''Material Return''',
    E'  -- 214 (§4.3): one P2 entry for the return (none before the cutover).\n' ||
    E'  v_gl := wardah_internal.inventory_gl_post_p2_214(p_org_id, ''mfg-issue-214:return:'' || v_id::text,\n' ||
    E'    ''MATERIAL_RETURN'', v_order_number, ''Material return '' || COALESCE(v_order_number, ''''));\n' ||
    E'  RETURN (SELECT to_jsonb(m) - ''idempotency_key'' FROM wardah_internal.mfg_issue_movements_207 m WHERE m.id = v_id)\n' ||
    E'         || jsonb_build_object(''replayed'', false, ''gl'', v_gl);']);

-- ---------------------------------------------------------------------------
-- 7. Rounding account mapping (§4.4, t6-a, t9): ROUNDING_DIFFERENCE is one P&L account (debit = credit), only for it.
-- ---------------------------------------------------------------------------
SELECT pg_temp.m214_edit('public.rpc_set_gl_event_mapping(uuid,text,text,text,text,text,boolean)', 'SET_MAPPING',
  ARRAY[
    E'  IF v_debit = v_credit THEN\n    RAISE EXCEPTION ''GL_EVENT_MAPPING_SAME_ACCOUNT'' USING ERRCODE = ''22023'';\n  END IF;\n'],
  ARRAY[
    E'  IF v_debit = v_credit AND v_event <> ''ROUNDING_DIFFERENCE'' THEN\n    RAISE EXCEPTION ''GL_EVENT_MAPPING_SAME_ACCOUNT'' USING ERRCODE = ''22023'';\n  END IF;\n' ||
    E'  -- 214 (t9): the rounding difference is one profit-and-loss account on both sides.\n' ||
    E'  IF v_event = ''ROUNDING_DIFFERENCE'' AND (v_debit <> v_credit OR NOT EXISTS (\n' ||
    E'       SELECT 1 FROM public.gl_accounts a\n' ||
    E'       WHERE a.org_id = p_org_id AND a.code = v_debit AND a.category IN (''REVENUE'', ''EXPENSE''))) THEN\n' ||
    E'    RAISE EXCEPTION ''GL_EVENT_MAPPING_ROUNDING_ACCOUNT_INVALID'' USING ERRCODE = ''22023'';\n  END IF;\n']);

-- ---------------------------------------------------------------------------
-- 8a. Warehouse account sources (§4.6 (4)): only the remap RPC changes them (transaction marker + non-client role).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.warehouse_account_source_guard_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $fn$
DECLARE
  v_ok boolean := false;
  v_wh_acc uuid;
BEGIN
  -- A client role never qualifies (checked first, without reading the marker table it has no access to).
  IF current_user NOT IN ('anon', 'authenticated', 'service_role') THEN
    v_ok := wardah_internal.inventory_gl_marker_held_214('remap', NEW.org_id);
  END IF;
  IF TG_TABLE_NAME = 'warehouses' THEN
    IF NEW.inventory_account_id IS DISTINCT FROM OLD.inventory_account_id AND NOT v_ok THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'WAREHOUSE_INVENTORY_REMAP_REQUIRES_RPC_214';
    END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.stock_account IS NOT DISTINCT FROM OLD.stock_account
     AND NEW.warehouse_id IS NOT DISTINCT FROM OLD.warehouse_id THEN
    RETURN NEW;
  END IF;
  IF v_ok THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    SELECT w.inventory_account_id INTO v_wh_acc FROM public.warehouses w WHERE w.id = NEW.warehouse_id;
    IF NEW.stock_account IS NULL OR NEW.stock_account IS NOT DISTINCT FROM v_wh_acc THEN
      RETURN NEW;
    END IF;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'WAREHOUSE_INVENTORY_REMAP_REQUIRES_RPC_214';
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.warehouse_account_source_guard_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_warehouse_account_source_guard_214 BEFORE UPDATE OF inventory_account_id ON public.warehouses
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.warehouse_account_source_guard_214();
CREATE TRIGGER zz_warehouse_account_source_guard_214 BEFORE INSERT OR UPDATE OF stock_account, warehouse_id
  ON public.warehouse_gl_mapping
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.warehouse_account_source_guard_214();

SELECT pg_temp.m214_set_body('public.update_warehouse_gl_mapping(uuid,uuid,uuid,uuid,uuid,uuid,uuid)', 'WAREHOUSE_MAPPING', $body$
BEGIN
    -- 214 (§4.6 (4)): an inventory account change goes through rpc_remap_warehouse_inventory_account_214 only; the
    -- refusal is raised, not swallowed. Other fields keep their pre-214 behaviour.
    IF p_stock_account IS NOT NULL AND (
         p_stock_account IS DISTINCT FROM (SELECT w.inventory_account_id FROM warehouses w WHERE w.id = p_warehouse_id)
         OR EXISTS (SELECT 1 FROM warehouse_gl_mapping m
                    WHERE m.warehouse_id = p_warehouse_id AND m.stock_account IS DISTINCT FROM p_stock_account)) THEN
        RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'WAREHOUSE_INVENTORY_REMAP_REQUIRES_RPC_214';
    END IF;
    BEGIN
        UPDATE warehouses
        SET
            expense_account_id = COALESCE(p_expense_account, expense_account_id),
            cost_center_id = COALESCE(p_cost_center, cost_center_id),
            updated_at = CURRENT_TIMESTAMP
        WHERE id = p_warehouse_id;

        INSERT INTO warehouse_gl_mapping (
            warehouse_id,
            org_id,
            stock_account,
            stock_adjustment_account,
            expenses_included_in_valuation,
            default_cogs_account,
            cost_center
        ) VALUES (
            p_warehouse_id,
            p_org_id,
            p_stock_account,
            p_stock_adjustment_account,
            p_expense_account,
            p_cogs_account,
            p_cost_center
        )
        ON CONFLICT (warehouse_id) DO UPDATE SET
            stock_adjustment_account = COALESCE(EXCLUDED.stock_adjustment_account, warehouse_gl_mapping.stock_adjustment_account),
            expenses_included_in_valuation = COALESCE(EXCLUDED.expenses_included_in_valuation, warehouse_gl_mapping.expenses_included_in_valuation),
            default_cogs_account = COALESCE(EXCLUDED.default_cogs_account, warehouse_gl_mapping.default_cogs_account),
            cost_center = COALESCE(EXCLUDED.cost_center, warehouse_gl_mapping.cost_center),
            updated_at = CURRENT_TIMESTAMP;
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'Error updating warehouse GL mapping: %', SQLERRM;
        RETURN FALSE;
    END;
    RETURN TRUE;
END;
$body$);

-- ---------------------------------------------------------------------------
-- 8b. Legacy completion (§4.9, s5): retired. After 214 every issue is posted when it happens; this body posted
--     MATERIAL_ISSUE for the whole order at completion, which would post the same material twice.
-- ---------------------------------------------------------------------------
SELECT pg_temp.m214_set_body('public.rpc_complete_manufacturing_order(jsonb)', 'LEGACY_COMPLETION', $body$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = 'LEGACY_COMPLETION_RETIRED_214',
    HINT = 'Material is posted at each issue (214); order completion arrives with migration 215.';
END
$body$);

-- ---------------------------------------------------------------------------
-- 9. Rounding account year close (§4.4). M214 builds no general year-close engine; this closes one account.
-- ---------------------------------------------------------------------------
-- (8) The empty engine hook: called first by both rounding-year RPCs, after the membership guard and before any
--     lock. Its body in 214 is RETURN only (no lock, no read); the annual-close migration replaces it by this
--     fingerprint (runbook §4) without touching the two RPCs.
CREATE FUNCTION wardah_internal.rounding_year_engine_gate_214(p_org uuid, p_fiscal_year integer, p_action text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  RETURN;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.rounding_year_engine_gate_214(uuid,integer,text) FROM PUBLIC, anon, authenticated, service_role;

-- ق9 hook (owner, 2026-12-07: ق9 is a precondition before the rounding close is available). The fiscal year of an
-- organization is read from organizations.fiscal_year_start; until that value is frozen (ق9, a separate early change)
-- a later edit would move every year boundary under closed years. In 214 this hook answers false, so the rounding
-- close and reopen are refused ROUNDING_YEAR_FISCAL_START_NOT_FROZEN without any lock or effect; the ق9 migration
-- replaces this body by its fingerprint (runbook §4) without touching the two RPCs.
CREATE FUNCTION wardah_internal.rounding_year_fiscal_start_frozen_214(p_org uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT false
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.rounding_year_fiscal_start_frozen_214(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Every account that is or was the organization's rounding account (review 2026-12-07, rounding close): every account
-- of the registry (named by a mapping row at any time, or carrying a P2 rounding line), of a current mapping row
-- (active or not), and of a close or reopen event. A change of the mapping from A to B, or its deactivation,
-- does not take A out of the year close, the closed-year guard or the rounding identity.
CREATE FUNCTION wardah_internal.rounding_accounts_214(p_org uuid)
RETURNS SETOF uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT u.account_id FROM wardah_internal.rounding_accounts_used_214 u WHERE u.org_id = p_org
  UNION
  SELECT a.id FROM public.gl_event_mappings m
  JOIN public.gl_accounts a ON a.org_id = m.org_id AND a.code IN (m.debit_account_code, m.credit_account_code)
  WHERE m.org_id = p_org AND m.event_code = 'ROUNDING_DIFFERENCE'
  UNION
  SELECT e.rounding_account_id FROM wardah_internal.rounding_year_events_214 e
  WHERE e.org_id = p_org AND e.rounding_account_id IS NOT NULL
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.rounding_accounts_214(uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION wardah_internal.rounding_mapping_register_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  INSERT INTO wardah_internal.rounding_accounts_used_214(org_id, account_id, source)
  SELECT a.org_id, a.id, 'mapping' FROM public.gl_accounts a
  WHERE (TG_OP = 'UPDATE' AND OLD.event_code = 'ROUNDING_DIFFERENCE' AND a.org_id = OLD.org_id
         AND a.code IN (OLD.debit_account_code, OLD.credit_account_code))
     OR (NEW.event_code = 'ROUNDING_DIFFERENCE' AND a.org_id = NEW.org_id
         AND a.code IN (NEW.debit_account_code, NEW.credit_account_code))
  ON CONFLICT DO NOTHING;
  RETURN NULL;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.rounding_mapping_register_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_rounding_mapping_register_214 AFTER INSERT OR UPDATE ON public.gl_event_mappings
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.rounding_mapping_register_214();

-- The registered event of the current transaction that a gl_entries row may carry (NULL if none). Closed registry
-- list: rounding_year_events_214 only (the annual engine adds its own registry by fingerprint replacement).
CREATE FUNCTION wardah_internal.period_end_registered_event_214(p_entry_id uuid, p_org uuid, p_reference_type text,
                                                               p_idempotency_key text, p_entry_date date)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT e.id FROM wardah_internal.rounding_year_events_214 e
  WHERE e.entry_id = p_entry_id
    AND e.org_id = p_org
    AND e.xact = pg_catalog.pg_current_xact_id()
    AND p_idempotency_key = 'rounding-year:' || e.id::text
    AND p_reference_type = CASE e.kind WHEN 'close' THEN 'ROUNDING_YEAR_CLOSE' ELSE 'ROUNDING_YEAR_REOPEN' END
    AND p_entry_date = wardah_internal.rounding_fy_end_214(e.org_id, e.fiscal_year)
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.period_end_registered_event_214(uuid,uuid,text,text,date)
  FROM PUBLIC, anon, authenticated, service_role;

-- (9) The shared registered period-end poster: no grants; source = the event; open or closed period accepted,
--     permanently_closed or undefined refused; every other journal control kept (balanced, two lines, non-zero,
--     deterministic idempotency key under uq_gl_entries_org_idem, 212 zone guard, 184 deferred integrity).
CREATE FUNCTION wardah_internal.post_registered_period_end_entry(p_registry regclass, p_event_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_e wardah_internal.rounding_year_events_214;
  v_date date;
  v_status text;
  v_journal uuid;
  v_number text;
  v_abs numeric;
BEGIN
  IF p_registry IS DISTINCT FROM 'wardah_internal.rounding_year_events_214'::regclass THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'PERIOD_END_REGISTRY_UNKNOWN';
  END IF;
  SELECT * INTO v_e FROM wardah_internal.rounding_year_events_214 WHERE id = p_event_id;
  IF NOT FOUND OR v_e.xact <> pg_catalog.pg_current_xact_id() THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'PERIOD_END_EVENT_NOT_IN_TRANSACTION';
  END IF;
  IF v_e.amount = 0 OR v_e.entry_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'ZERO_ENTRY: a zero event has no entry';
  END IF;
  PERFORM public.wardah_assert_org_member(v_e.org_id);
  v_date := wardah_internal.rounding_fy_end_214(v_e.org_id, v_e.fiscal_year);
  SELECT ap.status INTO v_status FROM public.accounting_periods ap
  WHERE ap.org_id = v_e.org_id AND v_date BETWEEN ap.start_date AND ap.end_date
  ORDER BY ap.start_date DESC LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ACCOUNTING_PERIOD_UNDEFINED: ' || v_date::text;
  END IF;
  IF v_status = 'permanently_closed' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'PERIOD_CLOSED: ' || v_date::text || ' permanently_closed';
  END IF;
  SELECT j.id INTO v_journal FROM public.journals j
  WHERE j.org_id = v_e.org_id AND j.is_active = true ORDER BY j.created_at ASC LIMIT 1;
  BEGIN
    v_number := public.generate_entry_number(v_journal);
  EXCEPTION WHEN OTHERS THEN
    BEGIN
      v_number := public.generate_entry_number(v_e.org_id, v_date);
    EXCEPTION WHEN OTHERS THEN
      v_number := 'JE-' || to_char(v_date, 'YYYY') || '-RY-' || upper(substr(replace(v_e.id::text, '-', ''), 1, 10));
    END;
  END;
  -- Review 2026-12-07, P2: both lines' accounts must be postable at posting time (the event stores them; either may
  -- have been deactivated since, for a reopen in particular). Account ids in order, so two posters never deadlock.
  PERFORM wardah_internal.inventory_gl_assert_postable_214(v_e.org_id, LEAST(v_e.rounding_account_id, v_e.retained_earnings_account_id),
            CASE WHEN v_e.rounding_account_id < v_e.retained_earnings_account_id THEN 'rounding' ELSE 'retained earnings' END);
  PERFORM wardah_internal.inventory_gl_assert_postable_214(v_e.org_id, GREATEST(v_e.rounding_account_id, v_e.retained_earnings_account_id),
            CASE WHEN v_e.rounding_account_id < v_e.retained_earnings_account_id THEN 'retained earnings' ELSE 'rounding' END);
  v_abs := abs(v_e.amount);
  INSERT INTO public.gl_entries (id, org_id, journal_id, entry_number, entry_date, entry_type, journal_origin,
    description, reference_type, reference_id, reference_number, status, total_debit, total_credit,
    idempotency_key, created_by)
  VALUES (v_e.entry_id, v_e.org_id, v_journal, v_number, v_date, 'adjustment', 'system',
    'Rounding difference account, fiscal year ' || v_e.fiscal_year || ' ' || v_e.kind || ' (cycle ' || v_e.cycle_no || ')',
    CASE v_e.kind WHEN 'close' THEN 'ROUNDING_YEAR_CLOSE' ELSE 'ROUNDING_YEAR_REOPEN' END, v_e.id,
    'RY-' || v_e.fiscal_year || '-' || v_e.cycle_no, 'draft', v_abs, v_abs,
    'rounding-year:' || v_e.id::text, auth.uid());
  -- The rounding account moves by -amount (the year's balance is cleared); retained earnings by +amount.
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit,
    currency_code, description)
  VALUES
    (v_e.org_id, v_e.org_id, v_e.entry_id, 1, v_e.rounding_account_id,
     GREATEST(-v_e.amount, 0), GREATEST(v_e.amount, 0), 'SAR', 'rounding difference'),
    (v_e.org_id, v_e.org_id, v_e.entry_id, 2, v_e.retained_earnings_account_id,
     GREATEST(v_e.amount, 0), GREATEST(-v_e.amount, 0), 'SAR', 'retained earnings');
  UPDATE public.gl_entries SET status = 'posted', posted_at = now(), posted_by = auth.uid() WHERE id = v_e.entry_id;
  RETURN v_e.entry_id;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.post_registered_period_end_entry(regclass,uuid)
  FROM PUBLIC, anon, authenticated, service_role;

-- (4) trg_gl_entries_period_guard: the narrow registry-bound exception. assert_period_open is unchanged.
SELECT pg_temp.m214_set_body('public.trg_gl_entries_period_guard()', 'PERIOD_GUARD', $body$
DECLARE
    v_status text;
BEGIN
    -- 214 (§4.4 (4)): a rounding-year close or reopen entry written by the registered poster for an event of this
    -- transaction, dated the last day of the event's year, may sit in a closed period; never a permanently closed
    -- one. Any other entry is checked exactly as before.
    IF NEW.reference_type IN ('ROUNDING_YEAR_CLOSE', 'ROUNDING_YEAR_REOPEN')
       AND wardah_internal.period_end_registered_event_214(NEW.id, NEW.org_id, NEW.reference_type,
                                                           NEW.idempotency_key, NEW.entry_date) IS NOT NULL THEN
        SELECT status INTO v_status FROM accounting_periods
        WHERE org_id = NEW.org_id AND NEW.entry_date BETWEEN start_date AND end_date
        ORDER BY start_date DESC LIMIT 1;
        IF v_status IN ('open', 'closed') THEN
            RETURN NEW;
        END IF;
    END IF;

    IF TG_OP = 'INSERT' THEN
        -- قيد جديد في فترة مقفلة؟
        PERFORM assert_period_open(NEW.org_id, NEW.entry_date);

    ELSIF TG_OP = 'UPDATE' THEN
        -- ترحيل قيد (draft → posted) في فترة مقفلة؟
        IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status = 'posted' THEN
            PERFORM assert_period_open(NEW.org_id, NEW.entry_date);
        END IF;
        -- نقل قيد إلى تاريخ في فترة مقفلة؟
        IF NEW.entry_date IS DISTINCT FROM OLD.entry_date THEN
            PERFORM assert_period_open(NEW.org_id, NEW.entry_date);
        END IF;
    END IF;

    RETURN NEW;
END;
$body$);

-- (5) Forgery: a ROUNDING_YEAR_* entry needs its registered event of this transaction.
CREATE FUNCTION wardah_internal.rounding_year_entry_forgery_guard_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  IF NEW.reference_type IN ('ROUNDING_YEAR_CLOSE', 'ROUNDING_YEAR_REOPEN')
     AND (TG_OP = 'INSERT' OR NEW.reference_type IS DISTINCT FROM OLD.reference_type
          OR NEW.entry_date IS DISTINCT FROM OLD.entry_date OR NEW.idempotency_key IS DISTINCT FROM OLD.idempotency_key)
     AND wardah_internal.period_end_registered_event_214(NEW.id, NEW.org_id, NEW.reference_type,
                                                         NEW.idempotency_key, NEW.entry_date) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'ROUNDING_YEAR_CLOSE_FORGED';
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.rounding_year_entry_forgery_guard_214() FROM PUBLIC, anon, authenticated, service_role;
-- Named to fire first among the BEFORE triggers on gl_entries, so a forged registry entry is refused as forged
-- (ROUNDING_YEAR_CLOSE_FORGED) even when the period guard would also refuse it.
CREATE TRIGGER a214_rounding_year_entry_forgery_guard BEFORE INSERT OR UPDATE ON public.gl_entries
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.rounding_year_entry_forgery_guard_214();

-- (4) Entry shape (deferred, 184 pattern): exactly two lines, the event's rounding and retained earnings accounts,
--     at the event's amount.
CREATE FUNCTION wardah_internal.rounding_year_entry_shape_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_entry uuid;
  v_e wardah_internal.rounding_year_events_214;
  v_ok boolean;
BEGIN
  -- Separate branches: PL/pgSQL resolves every field reference of an expression, so one CASE over both tables fails.
  IF TG_TABLE_NAME = 'gl_entries' THEN
    v_entry := COALESCE(NEW.id, OLD.id);
  ELSIF TG_OP = 'DELETE' THEN
    v_entry := OLD.entry_id;
  ELSE
    v_entry := NEW.entry_id;
  END IF;
  SELECT * INTO v_e FROM wardah_internal.rounding_year_events_214 WHERE entry_id = v_entry;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  SELECT count(*) = 2
     AND count(*) FILTER (WHERE l.account_id = v_e.rounding_account_id
                            AND l.debit = GREATEST(-v_e.amount, 0) AND l.credit = GREATEST(v_e.amount, 0)) = 1
     AND count(*) FILTER (WHERE l.account_id = v_e.retained_earnings_account_id
                            AND l.debit = GREATEST(v_e.amount, 0) AND l.credit = GREATEST(-v_e.amount, 0)) = 1
  INTO v_ok
  FROM public.gl_entry_lines l WHERE l.entry_id = v_entry;
  IF NOT v_ok OR NOT EXISTS (SELECT 1 FROM public.gl_entries g WHERE g.id = v_entry AND g.status = 'posted'
                               AND g.total_debit = abs(v_e.amount) AND g.total_credit = abs(v_e.amount)) THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'ROUNDING_YEAR_CLOSE_ENTRY_INVALID';
  END IF;
  RETURN NULL;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.rounding_year_entry_shape_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE CONSTRAINT TRIGGER zz_rounding_year_entry_shape_214 AFTER INSERT OR UPDATE ON public.gl_entries
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION wardah_internal.rounding_year_entry_shape_214();
CREATE CONSTRAINT TRIGGER zz_rounding_year_entry_shape_214 AFTER INSERT OR UPDATE OR DELETE ON public.gl_entry_lines
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION wardah_internal.rounding_year_entry_shape_214();

-- (3) No line on a rounding account dated in a closed rounding year, except the registered entries themselves.
CREATE FUNCTION wardah_internal.rounding_year_closed_line_guard_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_date date;
  v_ref text;
  v_idem text;
BEGIN
  -- Review 2026-12-07: every rounding account, not only the one the active mapping names today (a deactivated or
  -- changed mapping must not reopen a closed year's old account to new lines).
  IF NEW.account_id IS NULL OR NOT (
       EXISTS (SELECT 1 FROM wardah_internal.rounding_accounts_used_214 u
               WHERE u.org_id = NEW.org_id AND u.account_id = NEW.account_id)
       OR NEW.account_id = wardah_internal.inventory_gl_event_account_214(NEW.org_id, 'ROUNDING_DIFFERENCE')
       OR EXISTS (SELECT 1 FROM wardah_internal.rounding_year_events_214 e
                  WHERE e.org_id = NEW.org_id AND e.rounding_account_id = NEW.account_id)) THEN
    RETURN NEW;
  END IF;
  SELECT g.entry_date, g.reference_type, g.idempotency_key INTO v_date, v_ref, v_idem
  FROM public.gl_entries g WHERE g.id = NEW.entry_id;
  IF v_date IS NULL
     OR wardah_internal.rounding_year_state_214(NEW.org_id, wardah_internal.rounding_fy_of_214(NEW.org_id, v_date))
        IS DISTINCT FROM 'close' THEN
    RETURN NEW;
  END IF;
  IF v_ref IN ('ROUNDING_YEAR_CLOSE', 'ROUNDING_YEAR_REOPEN')
     AND wardah_internal.period_end_registered_event_214(NEW.entry_id, NEW.org_id, v_ref, v_idem, v_date) IS NOT NULL THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_CLOSED: ' || v_date::text;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.rounding_year_closed_line_guard_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_rounding_year_closed_line_guard_214 BEFORE INSERT OR UPDATE OF account_id, entry_id ON public.gl_entry_lines
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.rounding_year_closed_line_guard_214();

-- Shared checks of the two RPCs: the year's periods (missing / open / permanent), locked FOR UPDATE in date order.
CREATE FUNCTION wardah_internal.rounding_year_lock_periods_214(p_org uuid, p_fy integer, p_for_close boolean)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_start date := wardah_internal.rounding_fy_start_214(p_org, p_fy);
  v_end date := wardah_internal.rounding_fy_end_214(p_org, p_fy);
  v_m date;
BEGIN
  PERFORM 1 FROM public.accounting_periods ap
  WHERE ap.org_id = p_org AND ap.start_date <= v_end AND ap.end_date >= v_start
  ORDER BY ap.start_date, ap.id FOR UPDATE;
  IF p_for_close THEN
    v_m := v_start;
    WHILE v_m <= v_end LOOP
      IF NOT EXISTS (SELECT 1 FROM public.accounting_periods ap
                     WHERE ap.org_id = p_org AND ap.start_date <= v_m
                       AND ap.end_date >= (v_m + interval '1 month' - interval '1 day')::date) THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_PERIODS_MISSING: ' || to_char(v_m, 'YYYY-MM');
      END IF;
      v_m := (v_m + interval '1 month')::date;
    END LOOP;
    IF EXISTS (SELECT 1 FROM public.accounting_periods ap
               WHERE ap.org_id = p_org AND ap.start_date <= v_end AND ap.end_date >= v_start AND ap.status = 'open') THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_PERIODS_OPEN';
    END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM public.accounting_periods ap
             WHERE ap.org_id = p_org AND ap.start_date <= v_end AND ap.end_date >= v_start
               AND ap.status = 'permanently_closed') THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_PERIOD_PERMANENT';
  END IF;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.rounding_year_lock_periods_214(uuid,integer,boolean)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.rpc_close_rounding_year_214(p_org_id uuid, p_fiscal_year integer,
                                                  p_retained_earnings_account uuid, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_reason text := wardah_internal.mfg_text_norm_213(p_reason);
  v_start date;
  v_end date;
  v_last wardah_internal.rounding_year_events_214;
  v_round uuid;
  v_amount numeric;
  v_cycle int := 1;
  v_bad int;
  v_id uuid := gen_random_uuid();
  v_entry uuid;
  v_accounts uuid[];
  v_other text;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.rounding_year_engine_gate_214(p_org_id, p_fiscal_year, 'close');
  PERFORM wardah_internal.require_explicit_grant_214(p_org_id, 'accounting.rounding_year.close');
  IF wardah_internal.rounding_year_fiscal_start_frozen_214(p_org_id) IS NOT TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_FISCAL_START_NOT_FROZEN';
  END IF;
  IF v_reason IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'ROUNDING_YEAR_REASON_REQUIRED';
  END IF;
  IF p_fiscal_year IS NULL OR p_fiscal_year < 2000 OR p_fiscal_year > 2100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'INVALID_YEAR';
  END IF;
  PERFORM 1 FROM wardah_internal.inventory_gl_gates_214 WHERE org_id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_GATE_MISSING';
  END IF;
  v_start := wardah_internal.rounding_fy_start_214(p_org_id, p_fiscal_year);
  v_end := wardah_internal.rounding_fy_end_214(p_org_id, p_fiscal_year);
  PERFORM wardah_internal.rounding_year_lock_periods_214(p_org_id, p_fiscal_year, false);

  SELECT * INTO v_last FROM wardah_internal.rounding_year_events_214
  WHERE org_id = p_org_id AND fiscal_year = p_fiscal_year ORDER BY event_seq DESC LIMIT 1;
  IF FOUND THEN
    IF v_last.kind = 'close' THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_ALREADY_CLOSED';
    END IF;
    v_cycle := v_last.cycle_no + 1;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.gl_accounts a
                 WHERE a.id = p_retained_earnings_account AND a.org_id = p_org_id AND a.category = 'EQUITY'
                   AND a.is_active IS TRUE AND a.allow_posting IS NOT FALSE) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'ROUNDING_YEAR_RE_ACCOUNT_INVALID';
  END IF;
  -- Review 2026-12-07: the close needs the active rounding account, whatever the balance. Without it the year's
  -- balance would be read on no account and a zero close recorded over a posted balance (a false close).
  v_round := wardah_internal.inventory_gl_event_account_214(p_org_id, 'ROUNDING_DIFFERENCE');
  IF v_round IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_DIFFERENCE_MAPPING_MISSING';
  END IF;
  v_accounts := ARRAY(SELECT wardah_internal.rounding_accounts_214(p_org_id));

  -- (3) Prior years with lines on any rounding account (even netting to zero) must be closed; opening balance zero.
  SELECT count(*) INTO v_bad FROM (
    SELECT DISTINCT wardah_internal.rounding_fy_of_214(p_org_id, g.entry_date) AS fy
    FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
    WHERE l.org_id = p_org_id AND g.status = 'posted' AND g.entry_date < v_start AND l.account_id = ANY (v_accounts)
  ) y WHERE wardah_internal.rounding_year_state_214(p_org_id, y.fy) IS DISTINCT FROM 'close';
  IF v_bad > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_PRIOR_YEAR_NOT_CLOSED';
  END IF;
  IF EXISTS (SELECT 1 FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
             WHERE l.org_id = p_org_id AND g.status = 'posted' AND g.entry_date < v_start AND l.account_id = ANY (v_accounts)
             GROUP BY l.account_id HAVING sum(l.debit - l.credit) <> 0) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_PRIOR_YEAR_BALANCE_NONZERO';
  END IF;

  -- (4) Every month of the year covered; all periods closed; none permanently closed.
  PERFORM wardah_internal.rounding_year_lock_periods_214(p_org_id, p_fiscal_year, true);

  -- Review 2026-12-07: the mapping changed from A to B during the year. One close entry clears one account, so a
  -- balance of the year left on any other rounding account refuses the close (named); the owner moves it to the
  -- current account by an ordinary journal first. A balance netting to zero on A is no obstacle.
  SELECT string_agg(a.code, ',' ORDER BY a.code) INTO v_other
  FROM (SELECT l.account_id FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
        WHERE l.org_id = p_org_id AND g.status = 'posted' AND g.entry_date BETWEEN v_start AND v_end
          AND l.account_id = ANY (v_accounts) AND l.account_id <> v_round
        GROUP BY l.account_id HAVING sum(l.debit - l.credit) <> 0) x
  JOIN public.gl_accounts a ON a.id = x.account_id;
  IF v_other IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_BALANCE_ON_OTHER_ACCOUNT: ' || v_other;
  END IF;

  -- (2) The year's lines only (including earlier cycles' close and reopen entries of the same year).
  SELECT COALESCE(sum(l.debit - l.credit), 0) INTO v_amount
  FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
  WHERE l.org_id = p_org_id AND g.status = 'posted' AND l.account_id = v_round
    AND g.entry_date BETWEEN v_start AND v_end;
  v_entry := CASE WHEN v_amount <> 0 THEN gen_random_uuid() END;

  INSERT INTO wardah_internal.rounding_year_events_214 (id, org_id, fiscal_year, cycle_no, kind, amount,
    rounding_account_id, retained_earnings_account_id, entry_id, actor, reason)
  VALUES (v_id, p_org_id, p_fiscal_year, v_cycle, 'close', v_amount, v_round, p_retained_earnings_account,
    v_entry, auth.uid(), v_reason);
  IF v_entry IS NOT NULL THEN
    PERFORM wardah_internal.post_registered_period_end_entry('wardah_internal.rounding_year_events_214'::regclass, v_id);
  END IF;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'accounting.rounding_year.close', 'rounding_year', p_fiscal_year::text,
          jsonb_build_object('event_id', v_id, 'cycle_no', v_cycle, 'amount', v_amount, 'entry_id', v_entry),
          jsonb_build_object('source', 'rpc_close_rounding_year_214', 'migration', 214, 'reason', v_reason));
  RETURN jsonb_build_object('event_id', v_id, 'fiscal_year', p_fiscal_year, 'cycle_no', v_cycle, 'kind', 'close',
                            'amount', v_amount, 'entry_id', v_entry);
END
$fn$;
REVOKE ALL ON FUNCTION public.rpc_close_rounding_year_214(uuid,integer,uuid,text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_close_rounding_year_214(uuid,integer,uuid,text) TO authenticated;

CREATE FUNCTION public.rpc_reopen_rounding_year_214(p_org_id uuid, p_fiscal_year integer, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_reason text := wardah_internal.mfg_text_norm_213(p_reason);
  v_last wardah_internal.rounding_year_events_214;
  v_id uuid := gen_random_uuid();
  v_entry uuid;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.rounding_year_engine_gate_214(p_org_id, p_fiscal_year, 'reopen');
  PERFORM wardah_internal.require_explicit_grant_214(p_org_id, 'accounting.rounding_year.reopen');
  IF wardah_internal.rounding_year_fiscal_start_frozen_214(p_org_id) IS NOT TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_FISCAL_START_NOT_FROZEN';
  END IF;
  IF v_reason IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'ROUNDING_YEAR_REASON_REQUIRED';
  END IF;
  PERFORM 1 FROM wardah_internal.inventory_gl_gates_214 WHERE org_id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_GATE_MISSING';
  END IF;
  PERFORM wardah_internal.rounding_year_lock_periods_214(p_org_id, p_fiscal_year, false);
  SELECT * INTO v_last FROM wardah_internal.rounding_year_events_214
  WHERE org_id = p_org_id AND fiscal_year = p_fiscal_year ORDER BY event_seq DESC LIMIT 1;
  IF NOT FOUND OR v_last.kind <> 'close' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_YEAR_NOT_CLOSED';
  END IF;
  IF wardah_internal.rounding_year_state_214(p_org_id, p_fiscal_year + 1) = 'close' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_NEXT_YEAR_CLOSED';
  END IF;
  v_entry := CASE WHEN v_last.amount <> 0 THEN gen_random_uuid() END;
  INSERT INTO wardah_internal.rounding_year_events_214 (id, org_id, fiscal_year, cycle_no, kind, amount,
    rounding_account_id, retained_earnings_account_id, entry_id, reopens_event_id, actor, reason)
  VALUES (v_id, p_org_id, p_fiscal_year, v_last.cycle_no, 'reopen', -v_last.amount, v_last.rounding_account_id,
    v_last.retained_earnings_account_id, v_entry, v_last.id, auth.uid(), v_reason);
  IF v_entry IS NOT NULL THEN
    PERFORM wardah_internal.post_registered_period_end_entry('wardah_internal.rounding_year_events_214'::regclass, v_id);
  END IF;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'accounting.rounding_year.reopen', 'rounding_year', p_fiscal_year::text,
          jsonb_build_object('event_id', v_id, 'reopens_event_id', v_last.id, 'cycle_no', v_last.cycle_no,
                             'amount', -v_last.amount, 'entry_id', v_entry),
          jsonb_build_object('source', 'rpc_reopen_rounding_year_214', 'migration', 214, 'reason', v_reason));
  RETURN jsonb_build_object('event_id', v_id, 'fiscal_year', p_fiscal_year, 'cycle_no', v_last.cycle_no,
                            'kind', 'reopen', 'amount', -v_last.amount, 'entry_id', v_entry);
END
$fn$;
REVOKE ALL ON FUNCTION public.rpc_reopen_rounding_year_214(uuid,integer,text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_reopen_rounding_year_214(uuid,integer,text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 9b. ت8-و (paper §8 (و)): an inventory account without an opening row is "historical" when it had, before the
--     cutover, a posted journal line dated before the cutover date, or it was the inventory account in force at the
--     cutover of a warehouse that existed then (or that has a movement from before the cutover), or it was named by a
--     remap event dated before the cutover. Otherwise it was created after the cutover and its opening is zero by
--     definition, whatever happens on it later (movements, remaps to and from it). The account in force at the
--     cutover is read from the dated remap events, never from today's mapping. Review 2026-12-07, P1.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.inventory_gl_account_historical_214(p_org uuid, p_account uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  WITH cut AS (SELECT c.cutover_date, COALESCE(c.cutover_seq, 0) AS cutover_seq, c.created_at
               FROM wardah_internal.inventory_gl_cutover_214 c WHERE c.org_id = p_org)
  SELECT EXISTS (SELECT 1 FROM cut)
     AND p_account IS NOT NULL
     AND (EXISTS (SELECT 1 FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id, cut
                  WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = p_account
                    AND g.entry_date < cut.cutover_date)
          OR EXISTS (SELECT 1 FROM wardah_internal.warehouse_account_events_214 e, cut
                     WHERE e.org_id = p_org AND e.event_date < cut.cutover_date
                       AND p_account IN (e.old_account_id, e.new_account_id))
          OR EXISTS (SELECT 1 FROM public.warehouses w, cut
                     WHERE w.org_id = p_org
                       AND (w.created_at <= cut.created_at
                            OR EXISTS (SELECT 1 FROM public.stock_ledger_entries s
                                       WHERE s.org_id = p_org AND s.warehouse_id = w.id
                                         AND (s.entry_seq IS NULL OR s.entry_seq <= cut.cutover_seq)))
                       AND p_account = CASE
                         WHEN EXISTS (SELECT 1 FROM wardah_internal.warehouse_account_events_214 e
                                      WHERE e.warehouse_id = w.id AND e.event_date < cut.cutover_date)
                           THEN (SELECT e.new_account_id FROM wardah_internal.warehouse_account_events_214 e
                                 WHERE e.warehouse_id = w.id AND e.event_date < cut.cutover_date
                                 ORDER BY e.event_date DESC, e.event_seq DESC LIMIT 1)
                         WHEN EXISTS (SELECT 1 FROM wardah_internal.warehouse_account_events_214 e
                                      WHERE e.warehouse_id = w.id)
                           THEN (SELECT e.old_account_id FROM wardah_internal.warehouse_account_events_214 e
                                 WHERE e.warehouse_id = w.id ORDER BY e.event_date, e.event_seq LIMIT 1)
                         ELSE w.inventory_account_id END))
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_account_historical_214(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;

-- The union of inventory control accounts (ت8-ز) that drives the current and the as-of reconciliation and the cutover
-- report: every account with an inventory opening, every current warehouse source (both tables), every account named
-- by a remap event (also unlinked ones), every account recorded on an SLE row, and (review 2026-12-07, P1) every
-- inventory-class account (ASSET, subtype containing 'inventory' or 'stock', the same classification as the legacy
-- warehouse accounting setup) with a posted journal line dated before the cutover, even if it was never linked to a
-- warehouse and its lines net to zero. The WIP account (MATERIAL_ISSUE debit) and the rounding account are reconciled
-- on their own and never belong to this union. Before the cutover the GL arm reads every posted line.
CREATE FUNCTION wardah_internal.inventory_gl_union_accounts_214(p_org uuid)
RETURNS SETOF uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  WITH x AS (
    SELECT wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE') AS wip,
           wardah_internal.inventory_gl_event_account_214(p_org, 'ROUNDING_DIFFERENCE') AS rnd,
           (SELECT c.cutover_date FROM wardah_internal.inventory_gl_cutover_214 c WHERE c.org_id = p_org) AS cut
  ), u AS (
    SELECT o.account_id FROM wardah_internal.inventory_gl_openings_214 o WHERE o.org_id = p_org AND o.role = 'inventory'
    UNION SELECT w.inventory_account_id FROM public.warehouses w WHERE w.org_id = p_org AND w.inventory_account_id IS NOT NULL
    UNION SELECT m.stock_account FROM public.warehouse_gl_mapping m WHERE m.org_id = p_org AND m.stock_account IS NOT NULL
    UNION SELECT e.old_account_id FROM wardah_internal.warehouse_account_events_214 e WHERE e.org_id = p_org AND e.old_account_id IS NOT NULL
    UNION SELECT e.new_account_id FROM wardah_internal.warehouse_account_events_214 e WHERE e.org_id = p_org
    UNION SELECT s.gl_account_id FROM public.stock_ledger_entries s WHERE s.org_id = p_org AND s.gl_account_id IS NOT NULL
    UNION SELECT a.id FROM public.gl_accounts a, x
          WHERE a.org_id = p_org AND upper(a.category) = 'ASSET'
            AND (lower(COALESCE(a.subtype, '')) LIKE '%inventory%' OR lower(COALESCE(a.subtype, '')) LIKE '%stock%')
            AND a.id IS DISTINCT FROM x.wip AND a.id IS DISTINCT FROM x.rnd
            AND EXISTS (SELECT 1 FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
                        WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = a.id
                          AND (x.cut IS NULL OR g.entry_date < x.cut))
  )
  SELECT u.account_id FROM u
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_union_accounts_214(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- A warehouse created after the cutover may not be linked to a historical account whose opening is missing (ت8-و),
-- the same refusal as the remap RPC. Before the cutover (mode none) nothing changes.
CREATE FUNCTION wardah_internal.warehouse_new_account_opening_guard_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  IF NEW.inventory_account_id IS NULL THEN
    RETURN NEW;
  END IF;
  -- Review 2026-12-07, P3: the cutover state is read only after the organization's gate is held FOR SHARE (§4.7.1),
  -- so an insert racing the cutover either commits first (the cutover, FOR UPDATE, waits for it and sees the
  -- warehouse) or waits for the cutover and then sees mode p2. No transaction marker is left: this guard only reads.
  PERFORM 1 FROM wardah_internal.inventory_gl_gates_214 g WHERE g.org_id = NEW.org_id FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_GATE_MISSING';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214 c WHERE c.org_id = NEW.org_id)
     AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_openings_214 o
                     WHERE o.org_id = NEW.org_id AND o.account_id = NEW.inventory_account_id)
     AND wardah_internal.inventory_gl_account_historical_214(NEW.org_id, NEW.inventory_account_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_OPENING_MISSING: ' || NEW.inventory_account_id::text;
  END IF;
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.warehouse_new_account_opening_guard_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_warehouse_new_account_opening_guard_214 BEFORE INSERT ON public.warehouses
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.warehouse_new_account_opening_guard_214();

-- ---------------------------------------------------------------------------
-- 10. Warehouse inventory account remap (§4.6): explicit grant before and after the cutover (s4); mandatory reason;
--     checks before any write; after the cutover two zero-value SLE rows per bin and one reclass entry; the two
--     sources written together under the transaction marker.
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.rpc_remap_warehouse_inventory_account_214(p_org_id uuid, p_warehouse_id uuid,
  p_new_account_id uuid, p_event_date date, p_reason text, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_reason text := wardah_internal.mfg_text_norm_213(p_reason);
  v_key text := wardah_internal.mfg_text_norm_213(p_idempotency_key);
  v_prev wardah_internal.warehouse_account_events_214;
  v_mode text;
  v_cut wardah_internal.inventory_gl_cutover_214;
  v_old uuid;
  v_wh_org uuid;
  v_last date;
  v_move date;
  v_bins uuid[];
  v_bins2 uuid[];
  v_products uuid[];
  v_b record;
  v_id uuid := gen_random_uuid();
  v_total numeric := 0;
  v_entry uuid;
  v_res jsonb;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.require_explicit_grant_214(p_org_id, 'inventory.warehouse_account.remap');
  IF v_reason IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'WAREHOUSE_REMAP_REASON_REQUIRED';
  END IF;
  IF v_key IS NULL OR p_event_date IS NULL OR p_new_account_id IS NULL OR p_warehouse_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'WAREHOUSE_REMAP_PARAMETERS_REQUIRED';
  END IF;
  v_mode := wardah_internal.inventory_gl_gate_take_214(p_org_id);
  SELECT * INTO v_prev FROM wardah_internal.warehouse_account_events_214 WHERE org_id = p_org_id AND idempotency_key = v_key;
  IF FOUND THEN
    IF v_prev.warehouse_id <> p_warehouse_id OR v_prev.new_account_id <> p_new_account_id OR v_prev.event_date <> p_event_date THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'IDEMPOTENCY_KEY_CONFLICT';
    END IF;
    RETURN to_jsonb(v_prev) || jsonb_build_object('replayed', true);
  END IF;
  SELECT w.org_id, w.inventory_account_id INTO v_wh_org, v_old FROM public.warehouses w WHERE w.id = p_warehouse_id;
  IF NOT FOUND OR v_wh_org IS DISTINCT FROM p_org_id THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'WAREHOUSE_NOT_FOUND_OR_WRONG_ORG';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.gl_accounts a WHERE a.id = p_new_account_id AND a.org_id = p_org_id
                   AND a.category = 'ASSET' AND a.is_active IS TRUE AND a.allow_posting IS NOT FALSE) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'WAREHOUSE_REMAP_ACCOUNT_INVALID';
  END IF;
  IF v_old IS NOT DISTINCT FROM p_new_account_id THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'WAREHOUSE_REMAP_SAME_ACCOUNT';
  END IF;
  SELECT * INTO v_cut FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = p_org_id;
  -- Checks in the approved order, before any write.
  IF v_mode = 'p2' AND p_event_date < v_cut.cutover_date THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DATE_BEFORE_CUTOVER: ' || p_event_date::text;
  END IF;
  v_last := wardah_internal.warehouse_last_remap_date_214(p_warehouse_id);
  IF v_last IS NOT NULL AND p_event_date < v_last THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_REMAP_BEFORE_LAST_REMAP: ' || v_last::text;
  END IF;
  SELECT max(s.posting_date) INTO v_move FROM public.stock_ledger_entries s
  WHERE s.org_id = p_org_id AND s.warehouse_id = p_warehouse_id AND s.voucher_type IS DISTINCT FROM 'Warehouse Account Remap';
  IF v_move IS NOT NULL AND p_event_date < v_move THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_REMAP_BEFORE_LAST_MOVEMENT: ' || v_move::text;
  END IF;
  IF v_mode = 'p2'
     AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_openings_214 o
                     WHERE o.org_id = p_org_id AND o.account_id = p_new_account_id)
     -- ت8-و (review 2026-12-07, P1): historical by the evidence at the cutover only; an account created after the
     -- cutover stays new (opening zero) after remaps to and from it.
     AND wardah_internal.inventory_gl_account_historical_214(p_org_id, p_new_account_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_OPENING_MISSING: ' || p_new_account_id::text;
  END IF;

  IF v_mode = 'p2' THEN
    PERFORM wardah_internal.inventory_gl_assert_period_214(p_org_id, p_event_date);
    IF v_old IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_ACCOUNT_REQUIRED: ' || p_warehouse_id::text;
    END IF;
    -- §4.10: gate, then products, then the warehouse FOR UPDATE; a bin that appeared meanwhile refuses.
    SELECT COALESCE(array_agg(b.id ORDER BY b.id), '{}'::uuid[]), COALESCE(array_agg(DISTINCT b.product_id), '{}'::uuid[])
    INTO v_bins, v_products FROM public.bins b WHERE b.org_id = p_org_id AND b.warehouse_id = p_warehouse_id;
    PERFORM public.wardah_lock_products_for_stock_write(p_org_id, v_products);
    PERFORM 1 FROM public.warehouses w WHERE w.id = p_warehouse_id FOR UPDATE;
    -- Codex review of 7faf6fc1: the account, the last remap and the last movement were read before this lock; a
    -- concurrent remap (or movement) of the same warehouse that committed meanwhile changes them. Re-read under the lock
    -- and refuse rather than record a stale old account or overwrite a later-dated remap.
    IF (SELECT w.inventory_account_id FROM public.warehouses w WHERE w.id = p_warehouse_id) IS DISTINCT FROM v_old
       OR wardah_internal.warehouse_last_remap_date_214(p_warehouse_id) IS DISTINCT FROM v_last
       OR (SELECT max(s.posting_date) FROM public.stock_ledger_entries s
           WHERE s.org_id = p_org_id AND s.warehouse_id = p_warehouse_id
             AND s.voucher_type IS DISTINCT FROM 'Warehouse Account Remap') IS DISTINCT FROM v_move THEN
      RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'INVENTORY_REMAP_CONCURRENT_CHANGE';
    END IF;
    SELECT COALESCE(array_agg(b.id ORDER BY b.id), '{}'::uuid[]) INTO v_bins2
    FROM public.bins b WHERE b.org_id = p_org_id AND b.warehouse_id = p_warehouse_id;
    IF v_bins2 IS DISTINCT FROM v_bins THEN
      RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'INVENTORY_REMAP_CONCURRENT_CHANGE';
    END IF;
    INSERT INTO wardah_internal.inventory_gl_txn_markers_214(kind, org_id) VALUES ('remap', p_org_id) ON CONFLICT DO NOTHING;
    FOR v_b IN SELECT b.* FROM public.bins b WHERE b.id = ANY(v_bins) ORDER BY b.id FOR UPDATE LOOP
      INSERT INTO public.stock_ledger_entries (voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
        posting_date, actual_qty, qty_after_transaction, valuation_rate, stock_value, stock_value_difference,
        stock_queue, docstatus, org_id, created_by, gl_amount, gl_account_id)
      VALUES ('Warehouse Account Remap', v_id, 'REMAP-' || substr(v_id::text, 1, 8), v_b.product_id, p_warehouse_id,
        p_event_date, 0, COALESCE(v_b.actual_qty, 0), COALESCE(v_b.valuation_rate, 0), COALESCE(v_b.stock_value, 0), 0,
        v_b.stock_queue, 1, p_org_id, auth.uid(), -round(COALESCE(v_b.stock_value, 0), 2), v_old),
       ('Warehouse Account Remap', v_id, 'REMAP-' || substr(v_id::text, 1, 8), v_b.product_id, p_warehouse_id,
        p_event_date, 0, COALESCE(v_b.actual_qty, 0), COALESCE(v_b.valuation_rate, 0), COALESCE(v_b.stock_value, 0), 0,
        v_b.stock_queue, 1, p_org_id, auth.uid(), round(COALESCE(v_b.stock_value, 0), 2), p_new_account_id);
      v_total := v_total + round(COALESCE(v_b.stock_value, 0), 2);
    END LOOP;
    IF v_total <> 0 THEN
      -- Review 2026-12-07, P2: both accounts of the reclass must be postable (a zero-value remap posts no line, so an
      -- inactive old account with nothing on it may still be remapped away).
      PERFORM wardah_internal.inventory_gl_assert_postable_214(p_org_id, LEAST(v_old, p_new_account_id),
                CASE WHEN v_old < p_new_account_id THEN 'old inventory' ELSE 'new inventory' END);
      PERFORM wardah_internal.inventory_gl_assert_postable_214(p_org_id, GREATEST(v_old, p_new_account_id),
                CASE WHEN v_old < p_new_account_id THEN 'new inventory' ELSE 'old inventory' END);
      v_res := public.rpc_create_journal_entry(jsonb_build_object(
        'org_id', p_org_id, 'entry_date', p_event_date, 'idempotency_key', 'warehouse-remap-214:' || v_id::text,
        'reference_type', 'WAREHOUSE_ACCOUNT_REMAP', 'reference_number', 'REMAP-' || substr(v_id::text, 1, 8),
        'description', 'Warehouse inventory account remap', 'auto_post', true,
        'lines', jsonb_build_array(
          jsonb_build_object('account_id', p_new_account_id, 'debit', GREATEST(v_total, 0), 'credit', GREATEST(-v_total, 0)),
          jsonb_build_object('account_id', v_old, 'debit', GREATEST(-v_total, 0), 'credit', GREATEST(v_total, 0)))));
      v_entry := (v_res->>'entry_id')::uuid;
      INSERT INTO wardah_internal.inventory_gl_system_entries_214(entry_id, org_id, source, source_ref)
      VALUES (v_entry, p_org_id, 'warehouse_remap', 'warehouse-remap-214:' || v_id::text);
    END IF;
  ELSE
    -- s3: before the cutover the event is recorded with both accounts and audited; no SLE row and no entry.
    -- Codex review of c44b0309: the same lock order as p2 (products, then the warehouse), so a movement of a product
    -- of this warehouse is ordered either before the boundary (it committed first) or after it (it waited).
    SELECT COALESCE(array_agg(b.id ORDER BY b.id), '{}'::uuid[]), COALESCE(array_agg(DISTINCT b.product_id), '{}'::uuid[])
    INTO v_bins, v_products FROM public.bins b WHERE b.org_id = p_org_id AND b.warehouse_id = p_warehouse_id;
    PERFORM public.wardah_lock_products_for_stock_write(p_org_id, v_products);
    PERFORM 1 FROM public.warehouses w WHERE w.id = p_warehouse_id FOR UPDATE;
    -- Codex review of 7faf6fc1: the account, the last remap and the last movement were read before this lock; a
    -- concurrent remap (or movement) of the same warehouse that committed meanwhile changes them. Re-read under the lock
    -- and refuse rather than record a stale old account or overwrite a later-dated remap.
    IF (SELECT w.inventory_account_id FROM public.warehouses w WHERE w.id = p_warehouse_id) IS DISTINCT FROM v_old
       OR wardah_internal.warehouse_last_remap_date_214(p_warehouse_id) IS DISTINCT FROM v_last
       OR (SELECT max(s.posting_date) FROM public.stock_ledger_entries s
           WHERE s.org_id = p_org_id AND s.warehouse_id = p_warehouse_id
             AND s.voucher_type IS DISTINCT FROM 'Warehouse Account Remap') IS DISTINCT FROM v_move THEN
      RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'INVENTORY_REMAP_CONCURRENT_CHANGE';
    END IF;
    SELECT COALESCE(array_agg(b.id ORDER BY b.id), '{}'::uuid[]) INTO v_bins2
    FROM public.bins b WHERE b.org_id = p_org_id AND b.warehouse_id = p_warehouse_id;
    IF v_bins2 IS DISTINCT FROM v_bins THEN
      RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'INVENTORY_REMAP_CONCURRENT_CHANGE';
    END IF;
    INSERT INTO wardah_internal.inventory_gl_txn_markers_214(kind, org_id) VALUES ('remap', p_org_id) ON CONFLICT DO NOTHING;
  END IF;

  UPDATE public.warehouses SET inventory_account_id = p_new_account_id, updated_at = CURRENT_TIMESTAMP
  WHERE id = p_warehouse_id;
  INSERT INTO public.warehouse_gl_mapping (warehouse_id, org_id, stock_account)
  VALUES (p_warehouse_id, p_org_id, p_new_account_id)
  ON CONFLICT (warehouse_id) DO UPDATE SET stock_account = EXCLUDED.stock_account, updated_at = CURRENT_TIMESTAMP;
  -- Both markers of this call go before it returns: 'remap' (set above) and 'gate' (set by the gate in mode p2; the
  -- remap does not go through the issue poster, which removes it for the writers). Review 2026-12-07: a committed
  -- remap left its 'gate' row behind.
  DELETE FROM wardah_internal.inventory_gl_txn_markers_214
  WHERE xact = pg_catalog.pg_current_xact_id() AND kind IN ('remap', 'gate') AND org_id = p_org_id;

  INSERT INTO wardah_internal.warehouse_account_events_214 (id, org_id, warehouse_id, event_date, old_account_id,
    new_account_id, reclass_entry_id, posted, idempotency_key, actor, reason, boundary_seq)
  VALUES (v_id, p_org_id, p_warehouse_id, p_event_date, v_old, p_new_account_id, v_entry, v_mode = 'p2', v_key,
    auth.uid(), v_reason, nextval('wardah_internal.sle_entry_seq_212'));
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, old_data, new_data, metadata)
  VALUES (p_org_id, auth.uid(), 'inventory.warehouse_account.remap', 'warehouse', p_warehouse_id::text,
          jsonb_build_object('inventory_account_id', v_old),
          jsonb_build_object('inventory_account_id', p_new_account_id, 'event_id', v_id, 'event_date', p_event_date,
                             'reclass_entry_id', v_entry, 'reclass_amount', v_total),
          jsonb_build_object('source', 'rpc_remap_warehouse_inventory_account_214', 'migration', 214,
                             'mode', v_mode, 'reason', v_reason));
  RETURN (SELECT to_jsonb(e) FROM wardah_internal.warehouse_account_events_214 e WHERE e.id = v_id)
         || jsonb_build_object('replayed', false, 'reclass_amount', v_total);
END
$fn$;
REVOKE ALL ON FUNCTION public.rpc_remap_warehouse_inventory_account_214(uuid,uuid,uuid,date,text,text)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_remap_warehouse_inventory_account_214(uuid,uuid,uuid,date,text,text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 10b. Control accounts after the cutover (review 2026-12-06, item 1). In mode p2 no entry may carry a line on an
--      inventory or WIP control account unless an internal poster registered it in the same transaction
--      (inventory_gl_system_entries_214). This covers manual entries (also by an organization admin: the trigger
--      reads no permission), posting an earlier draft, reversals and later edits of a system entry. The check is
--      deferred to COMMIT, so the 178 journal_origin update made after the lines does not matter, and it does not
--      read reference_type, entry_type or journal_origin. A draft that never posts may still be cancelled.
--      Control accounts: every account with an opening, every current warehouse source (both tables), every account
--      of a remap event, and the WIP account (MATERIAL_ISSUE debit).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.inventory_gl_is_control_account_214(p_org uuid, p_account uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT p_account IS NOT NULL AND (
       EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_openings_214 o WHERE o.org_id = p_org AND o.account_id = p_account)
    OR EXISTS (SELECT 1 FROM public.warehouses w WHERE w.org_id = p_org AND w.inventory_account_id = p_account)
    OR EXISTS (SELECT 1 FROM public.warehouse_gl_mapping m WHERE m.org_id = p_org AND m.stock_account = p_account)
    OR EXISTS (SELECT 1 FROM wardah_internal.warehouse_account_events_214 e
               WHERE e.org_id = p_org AND p_account IN (e.old_account_id, e.new_account_id))
    OR p_account = wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE'))
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_is_control_account_214(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Cost (review 2026-12-07, measured by acceptance_214_perf.sh): a line event checks only its own line (and the old
-- one on an update), never the whole entry, so an entry of N lines costs O(N) at COMMIT, not O(N^2); an entry event
-- (posting or editing a header) checks each distinct account of the entry once. Same refusals as before.
CREATE FUNCTION wardah_internal.inventory_gl_control_account_guard_214()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_entries uuid[];
  v_e uuid;
  v_g record;
  v_control boolean;
BEGIN
  IF TG_TABLE_NAME = 'gl_entries' THEN
    IF OLD.status IS DISTINCT FROM 'posted' AND NEW.status IS DISTINCT FROM 'posted' THEN
      RETURN NULL;  -- a draft that is not being posted (e.g. cancelled)
    END IF;
    v_entries := ARRAY[NEW.id];
  ELSE
    v_entries := ARRAY[NEW.entry_id];
    IF TG_OP = 'UPDATE' AND OLD.entry_id IS DISTINCT FROM NEW.entry_id THEN
      v_entries := v_entries || OLD.entry_id;
    END IF;
  END IF;
  FOREACH v_e IN ARRAY v_entries LOOP
    SELECT g.id, g.org_id, g.entry_number INTO v_g FROM public.gl_entries g WHERE g.id = v_e;
    CONTINUE WHEN v_g.id IS NULL;
    CONTINUE WHEN wardah_internal.inventory_gl_mode_214(v_g.org_id) IS DISTINCT FROM 'p2';
    IF TG_TABLE_NAME = 'gl_entries' THEN
      v_control := EXISTS (SELECT 1 FROM (SELECT DISTINCT l.account_id FROM public.gl_entry_lines l WHERE l.entry_id = v_e) d
                           WHERE wardah_internal.inventory_gl_is_control_account_214(v_g.org_id, d.account_id));
    ELSE
      v_control := wardah_internal.inventory_gl_is_control_account_214(v_g.org_id, NEW.account_id)
                   OR (TG_OP = 'UPDATE' AND wardah_internal.inventory_gl_is_control_account_214(OLD.org_id, OLD.account_id));
    END IF;
    CONTINUE WHEN NOT v_control;
    CONTINUE WHEN EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_system_entries_214 r
                          WHERE r.entry_id = v_e AND r.org_id = v_g.org_id AND r.xact = pg_catalog.pg_current_xact_id());
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY: ' || COALESCE(v_g.entry_number, v_e::text);
  END LOOP;
  RETURN NULL;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_control_account_guard_214() FROM PUBLIC, anon, authenticated, service_role;
CREATE CONSTRAINT TRIGGER zz_inventory_gl_control_account_guard_214 AFTER UPDATE ON public.gl_entries
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_gl_control_account_guard_214();
CREATE CONSTRAINT TRIGGER zz_inventory_gl_control_account_guard_214 AFTER INSERT OR UPDATE ON public.gl_entry_lines
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_gl_control_account_guard_214();

-- ---------------------------------------------------------------------------
-- 11. Zero-tolerance reconciliation (§4.8, t7). For an organization with a cutover and a date on or after it, every
--     control account: ledger = opening + sum(gl_amount) of its rows after cutover_seq dated up to D (grouped on the
--     recorded gl_account_id); WIP: ledger = sum(round(cost_material at D, 2)); rounding: ledger lines (excluding the
--     registered year-close entries) = sum of the recorded rounding lines. No tolerance. Before the cutover (or a date
--     before it) the 212 method is returned unchanged.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.inventory_gl_recon_p2_214(p_org uuid, p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_cut wardah_internal.inventory_gl_cutover_214;
  v_wip_acc uuid := wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE');
  v_round_acc uuid := wardah_internal.inventory_gl_event_account_214(p_org, 'ROUNDING_DIFFERENCE');
  v_accounts jsonb;
  v_wip jsonb;
  v_round jsonb;
  v_all boolean;
BEGIN
  SELECT * INTO v_cut FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = p_org;
  IF NOT FOUND OR p_as_of < v_cut.cutover_date THEN
    RETURN NULL;
  END IF;
  WITH accts AS (
    -- ت8-ز: one union for the current and the as-of reconciliation and the cutover report (review 2026-12-07, P1:
    -- historical GL-only inventory accounts included).
    SELECT u AS account_id FROM wardah_internal.inventory_gl_union_accounts_214(p_org) u
  ), calc AS (
    SELECT a.account_id,
           (SELECT o.opening FROM wardah_internal.inventory_gl_openings_214 o
            WHERE o.org_id = p_org AND o.account_id = a.account_id) AS opening,
           wardah_internal.inventory_gl_account_historical_214(p_org, a.account_id) AS historical,
           COALESCE((SELECT sum(s.gl_amount) FROM public.stock_ledger_entries s
                     WHERE s.org_id = p_org AND s.gl_account_id = a.account_id
                       AND s.entry_seq > COALESCE(v_cut.cutover_seq, 0) AND s.posting_date <= p_as_of), 0) AS movements,
           COALESCE((SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
                     WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = a.account_id
                       AND g.entry_date <= p_as_of), 0) AS ledger
    FROM accts a
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'account_id', c.account_id,
           'code', (SELECT ga.code FROM public.gl_accounts ga WHERE ga.id = c.account_id),
           -- ت8-و: no opening row -> created after the cutover: opening zero, reconciled on its movements; or
           -- historical: CUTOVER_OPENING_MISSING whatever its balance (never read as zero).
           'opening', CASE WHEN c.opening IS NULL AND c.historical THEN NULL ELSE COALESCE(c.opening, 0) END,
           'opening_basis', CASE WHEN c.opening IS NOT NULL THEN 'cutover'
                                 WHEN c.historical THEN 'missing' ELSE 'created_after_cutover' END,
           'subledger', COALESCE(c.opening, 0) + c.movements, 'gl', c.ledger,
           'difference', CASE WHEN c.opening IS NULL AND c.historical THEN NULL
                              ELSE c.ledger - (COALESCE(c.opening, 0) + c.movements) END,
           'status', CASE WHEN c.opening IS NULL AND c.historical THEN 'CUTOVER_OPENING_MISSING'
                          WHEN c.ledger = COALESCE(c.opening, 0) + c.movements THEN 'balanced' ELSE 'unbalanced' END)
           ORDER BY c.account_id), '[]'::jsonb),
         COALESCE(bool_and(NOT (c.opening IS NULL AND c.historical)
                           AND c.ledger = COALESCE(c.opening, 0) + c.movements), true)
  INTO v_accounts, v_all
  FROM calc c;

  -- WIP at D: each log's cost_material less the movements on it dated after D (cost_material changes only through
  -- 207 movements after the cutover), rounded per log.
  WITH logs AS (
    SELECT w.id, round(COALESCE(w.cost_material, 0)
             - COALESCE((SELECT sum(CASE WHEN m.kind IN ('return', 'backflush_reversal') THEN -m.value ELSE m.value END)
                         FROM wardah_internal.mfg_issue_movements_207 m
                         WHERE m.stage_wip_log_id = w.id AND m.posting_date > p_as_of), 0), 2) AS v
    FROM public.stage_wip_log w WHERE w.org_id = p_org
  ), led AS (
    SELECT COALESCE(sum(l.debit - l.credit), 0) AS ledger FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
    WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = v_wip_acc AND g.entry_date <= p_as_of
  )
  SELECT jsonb_build_object('account_id', v_wip_acc, 'subledger', (SELECT COALESCE(sum(v), 0) FROM logs),
           'gl', led.ledger, 'difference', led.ledger - (SELECT COALESCE(sum(v), 0) FROM logs))
  INTO v_wip FROM led;
  v_all := v_all AND v_wip_acc IS NOT NULL AND (v_wip->>'difference')::numeric = 0;

  -- Every rounding account (review 2026-12-07: a mapping changed from A to B or deactivated keeps A in the identity).
  SELECT jsonb_build_object('account_id', v_round_acc,
           'gl', COALESCE(sum(l.debit - l.credit), 0),
           'recorded', COALESCE((SELECT sum(r.amount) FROM wardah_internal.inventory_gl_rounding_sources_214 r
                                 JOIN public.gl_entries g2 ON g2.id = r.entry_id
                                 WHERE r.org_id = p_org AND g2.entry_date <= p_as_of), 0))
  INTO v_round
  FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
  WHERE g.org_id = p_org AND g.status = 'posted' AND g.entry_date <= p_as_of
    AND l.account_id IN (SELECT wardah_internal.rounding_accounts_214(p_org))
    AND g.entry_date >= v_cut.cutover_date
    AND NOT EXISTS (SELECT 1 FROM wardah_internal.rounding_year_events_214 e WHERE e.entry_id = g.id);
  v_round := v_round || jsonb_build_object('difference', (v_round->>'gl')::numeric - (v_round->>'recorded')::numeric);
  v_all := v_all AND (v_round->>'difference')::numeric = 0;

  RETURN jsonb_build_object('cutover_date', v_cut.cutover_date, 'cutover_seq', v_cut.cutover_seq,
                            'accounts', v_accounts, 'wip', v_wip, 'rounding', v_round, 'all_zero', v_all);
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_recon_p2_214(uuid,date) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 12. Cutover readiness report and cutover RPC (design §4.7, paper ت8; review 2026-12-07, runbook §8.1).
--     The report is read-only. Per account of the union (ت8-ز) it gives the ledger balance, the opening the cutover
--     would write (Σ round2(bin), zero without a bin) and the named items between them (ت8-ب):
--       bin_rounding     Σ round2(bin) - Σ bin;
--       bin_drift        Σ bin - Σ svd of the bins' rows (each drifting bin listed below with the replay of (ج));
--       remap_transfer   rows of the account's current bins that were posted while another account was in force
--                        (a pre-cutover remap, s3), minus this account's rows now held by other warehouses' bins;
--       unposted_issues  Σ svd of the historical issue and return rows in force on the account (K3 catch-up), less
--                        what the retired legacy completion posted on it (idempotency key MATERIAL_ISSUE:<order>);
--       unexplained      what is left. Never buried: CUTOVER_UNEXPLAINED_DIFFERENCE unless zero (the owner's
--                        classification at the cutover itself, ت8-ب). Historical document rounding is not separated
--                        from it here: the documents (receipts, adjustments, deliveries) are posted by the writers of
--                        ت10-ب, which also bring the cutover's writing body.
--     Bins whose value differs from Σ svd (ت8-ج): the old writer's arithmetic is replayed over the bin's rows
--     (inventory_gl_bin_replay_214), never reading a stored stock_value; explained only when the replay equals the bin
--     and the last row, every row's recorded difference is the one the arithmetic produces, and the drift stays within
--     0.0001 per row; else CUTOVER_BIN_DRIFT_UNEXPLAINED. WIP per (order, stage, period) log (ت8-ط): cost_material against the net of
--     its 207 movements; any difference CUTOVER_WIP_UNEXPLAINED even when the totals agree. Warehouse sources (s1):
--     CUTOVER_WAREHOUSE_ACCOUNT_SOURCES_DIVERGE. The date (ت8-أ): the first day of an open period, every earlier period
--     closed. The writers gate (s2): every function that writes stock rows without taking the gate
--     (inventory_gl_unconverted_writers_214); in 214 there are always some (receipts, adjustments, deliveries,
--     manual movements: ت10-ب), so blocking always holds CUTOVER_WRITERS_NOT_CONVERTED.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.inventory_gl_unconverted_writers_214()
RETURNS SETOF text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT p.oid::regprocedure::text
  FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'wardah_internal')
    AND (p.prosrc ~* 'insert\s+into\s+(public\.)?stock_ledger_entries' OR p.prosrc ~ 'wardah_apply_stock_(incoming|outgoing)')
    AND p.prosrc !~ 'inventory_gl_(writer_begin|gate_take)_214'
    AND p.proname !~ '^wardah_apply_stock_'
  ORDER BY 1
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_unconverted_writers_214() FROM PUBLIC, anon, authenticated, service_role;

-- The historical rows of the cutover report and the account in force when each was posted (dated remap events; never
-- today's link). Codex review of 306fdf01 (P1): a set-returning function, not a session temporary table, so nothing the
-- caller created in pg_temp (a table with its own triggers, a view) runs inside the SECURITY DEFINER report.
CREATE FUNCTION wardah_internal.inventory_gl_cutover_rows_214(p_org uuid, p_has_cutover boolean, p_cutover_seq bigint)
RETURNS TABLE (id uuid, warehouse_id uuid, product_id uuid, svd numeric, issue boolean, acc uuid)
LANGUAGE sql
STABLE
SET search_path = ''
AS $fn$
SELECT s.id, s.warehouse_id, s.product_id, COALESCE(s.stock_value_difference, 0),
       s.voucher_type IN ('Material Consumption', 'Material Return'),
       COALESCE(s.gl_account_id,
         -- an event dated the row's own day is in force for the row only if the row is above its movement-sequence
         -- boundary (Codex review of c44b0309: not created_at, which is the transaction start); a row without
         -- entry_seq predates 212 and so every remap
         (SELECT e.new_account_id FROM wardah_internal.warehouse_account_events_214 e
          WHERE e.warehouse_id = s.warehouse_id
            AND (e.event_date < s.posting_date
                 OR (e.event_date = s.posting_date AND s.entry_seq IS NOT NULL AND s.entry_seq > e.boundary_seq))
          ORDER BY e.event_date DESC, e.event_seq DESC LIMIT 1),
         (SELECT e.old_account_id FROM wardah_internal.warehouse_account_events_214 e
          WHERE e.warehouse_id = s.warehouse_id ORDER BY e.event_date, e.event_seq LIMIT 1),
         w.inventory_account_id)
FROM public.stock_ledger_entries s JOIN public.warehouses w ON w.id = s.warehouse_id
WHERE s.org_id = p_org AND (NOT p_has_cutover OR s.entry_seq IS NULL OR s.entry_seq <= p_cutover_seq);
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_cutover_rows_214(uuid,boolean,bigint) FROM PUBLIC, anon, authenticated, service_role;

-- ت8-ج (owner review of 4ac37173, P1; review of 3a5a57ef): the old writer's arithmetic replayed over the bin's recorded
-- rows, in entry order (rows without entry_seq first, by posting_datetime and id, as in 212). Weighted Average, as the
-- pre-214 writers (wardah_apply_stock_outgoing / _incoming, rpc_cancel_stock_adjustment):
--   outgoing (actual_qty < 0): rate = value / quantity before the row (0 when the quantity is not positive);
--                              cogs = qty x rate; the row's stock_value_difference MUST be round(-cogs, 4) (the writer
--                              stored -cogs in a numeric(20,4) column); value = round(greatest(value - cogs, 0), 4)
--   cancellation reversal ('Stock Adjustment Reversal'): the writer restored the bin to the state before the adjustment
--                              (value and quantity before the first row of that voucher on the bin); its difference
--                              MUST be the negated difference of a cancelled original row of the same voucher
--   any other row (receipt, return, remap, value-only): value = round(value + stock_value_difference, 4)
-- Every row whose recorded difference the arithmetic does not produce is listed in svd_mismatches (sle_id, recorded,
-- replay): one such row leaves the bin unexplained even when its final value, the bin and the last row agree (a
-- forged -1.0001 against an exact -1.0000). The replay never reads a row's or the bin's stock_value, so a stored value
-- the arithmetic does not produce is not "proven". A product not on Weighted Average returns a NULL value (FIFO/LIFO,
-- OPEN-ت-1: never proven here).
CREATE FUNCTION wardah_internal.inventory_gl_bin_replay_214(p_org uuid, p_warehouse uuid, p_product uuid,
  p_has_cutover boolean, p_cutover_seq bigint)
RETURNS TABLE (replay_value numeric, outgoing_rows integer, svd_mismatches jsonb)
LANGUAGE plpgsql
STABLE
SET search_path = ''
AS $fn$
DECLARE
  v_q numeric := 0;
  v_v numeric := 0;
  v_rate numeric;
  v_cogs numeric;
  v_expect numeric;
  v_out integer := 0;
  v_bad jsonb := '[]'::jsonb;
  v_before jsonb := '{}'::jsonb;  -- voucher_id -> [quantity, value] before the voucher's first row on this bin
  v_r record;
BEGIN
  IF COALESCE((SELECT p.valuation_method FROM public.products p WHERE p.id = p_product), 'Weighted Average')
       <> 'Weighted Average' THEN
    RETURN QUERY SELECT NULL::numeric, NULL::integer, NULL::jsonb;
    RETURN;
  END IF;
  FOR v_r IN
    SELECT s.id, s.voucher_type, s.voucher_id, COALESCE(s.actual_qty, 0) AS qty,
           COALESCE(s.stock_value_difference, 0) AS svd
    FROM public.stock_ledger_entries s
    WHERE s.org_id = p_org AND s.warehouse_id = p_warehouse AND s.product_id = p_product
      AND (NOT p_has_cutover OR s.entry_seq IS NULL OR s.entry_seq <= p_cutover_seq)
    ORDER BY s.entry_seq IS NOT NULL, s.entry_seq, s.posting_datetime, s.id
  LOOP
    IF v_r.voucher_id IS NOT NULL AND v_r.voucher_type = 'Stock Adjustment'
       AND NOT v_before ? v_r.voucher_id::text THEN
      v_before := v_before || jsonb_build_object(v_r.voucher_id::text, jsonb_build_array(v_q, v_v));
    END IF;
    IF v_r.voucher_type = 'Stock Adjustment Reversal' THEN
      IF v_r.voucher_id IS NULL OR NOT v_before ? v_r.voucher_id::text
         OR NOT EXISTS (SELECT 1 FROM public.stock_ledger_entries o
                        WHERE o.org_id = p_org AND o.warehouse_id = p_warehouse AND o.product_id = p_product
                          AND o.voucher_type = 'Stock Adjustment' AND o.voucher_id = v_r.voucher_id
                          AND o.is_cancelled IS TRUE
                          AND COALESCE(o.actual_qty, 0) = -v_r.qty
                          AND COALESCE(o.stock_value_difference, 0) = -v_r.svd) THEN
        v_bad := v_bad || jsonb_build_object('sle_id', v_r.id, 'recorded', v_r.svd, 'replay', NULL);
        v_v := round(v_v + v_r.svd, 4);
        v_q := v_q + v_r.qty;
      ELSE
        v_q := (v_before -> v_r.voucher_id::text ->> 0)::numeric;
        v_v := (v_before -> v_r.voucher_id::text ->> 1)::numeric;
      END IF;
    ELSIF v_r.qty < 0 THEN
      v_out := v_out + 1;
      v_rate := CASE WHEN v_q > 0 THEN v_v / v_q ELSE 0 END;
      v_cogs := (-v_r.qty) * v_rate;
      v_expect := round(-v_cogs, 4);
      IF v_r.svd <> v_expect THEN
        v_bad := v_bad || jsonb_build_object('sle_id', v_r.id, 'recorded', v_r.svd, 'replay', v_expect);
      END IF;
      v_v := round(GREATEST(v_v - v_cogs, 0), 4);
      v_q := v_q + v_r.qty;
    ELSE
      v_v := round(v_v + v_r.svd, 4);
      v_q := v_q + v_r.qty;
    END IF;
  END LOOP;
  RETURN QUERY SELECT v_v, v_out, v_bad;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_bin_replay_214(uuid,uuid,uuid,boolean,bigint) FROM PUBLIC, anon, authenticated, service_role;

-- Read only: it writes no table (the historical rows come from inventory_gl_cutover_rows_214, not a temporary table).
CREATE FUNCTION wardah_internal.inventory_gl_cutover_report_core_214(p_org uuid, p_cutover_date date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_mode text := wardah_internal.inventory_gl_mode_214(p_org);
  v_cut wardah_internal.inventory_gl_cutover_214;
  v_date date := COALESCE(p_cutover_date, wardah_internal.org_local_date_212(p_org, now()));
  v_wip_acc uuid := wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE');
  v_blocking text[] := '{}';
  v_period record;
  v_writers jsonb;
  v_sources jsonb;
  v_accounts jsonb;
  v_bins jsonb;
  v_wip_keys jsonb;
  v_wip jsonb;
  v_missing jsonb;
  v_no_account jsonb;
BEGIN
  SELECT * INTO v_cut FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = p_org;
  IF v_mode = 'p2' THEN
    v_blocking := v_blocking || 'CUTOVER_ALREADY_EXECUTED'::text;
  END IF;

  SELECT COALESCE(jsonb_agg(w), '[]'::jsonb) INTO v_writers FROM wardah_internal.inventory_gl_unconverted_writers_214() w;
  IF jsonb_array_length(v_writers) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_WRITERS_NOT_CONVERTED'::text;
  END IF;

  -- ت8-أ: the first day of an open period; every earlier period closed (or permanently closed).
  SELECT ap.start_date, ap.status INTO v_period FROM public.accounting_periods ap
  WHERE ap.org_id = p_org AND v_date BETWEEN ap.start_date AND ap.end_date ORDER BY ap.start_date DESC LIMIT 1;
  IF NOT FOUND OR v_period.start_date <> v_date OR v_period.status <> 'open' THEN
    v_blocking := v_blocking || 'CUTOVER_DATE_NOT_OPEN_PERIOD_START'::text;
  END IF;
  IF EXISTS (SELECT 1 FROM public.accounting_periods ap WHERE ap.org_id = p_org AND ap.start_date < v_date AND ap.status = 'open') THEN
    v_blocking := v_blocking || 'CUTOVER_EARLIER_PERIOD_OPEN'::text;
  END IF;
  IF v_wip_acc IS NULL THEN
    v_blocking := v_blocking || 'MATERIAL_ISSUE_MAPPING_MISSING'::text;
  END IF;

  -- s1: the two warehouse sources.
  SELECT COALESCE(jsonb_agg(jsonb_build_object('warehouse_id', w.id, 'code', w.code,
           'inventory_account_id', w.inventory_account_id, 'stock_account', m.stock_account) ORDER BY w.code, w.id), '[]'::jsonb)
  INTO v_sources
  FROM public.warehouses w LEFT JOIN public.warehouse_gl_mapping m ON m.warehouse_id = w.id
  WHERE w.org_id = p_org AND w.inventory_account_id IS DISTINCT FROM m.stock_account
    AND (w.inventory_account_id IS NOT NULL OR m.stock_account IS NOT NULL);
  IF jsonb_array_length(v_sources) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_WAREHOUSE_ACCOUNT_SOURCES_DIVERGE'::text;
  END IF;
  -- Owner review of 4ac37173 (P2; design §8 item 2): a warehouse with no inventory account in either source. Its bins
  -- belong to no account of the union, so their value must not vanish from the report: listed with its quantity and
  -- value, and blocking (CUTOVER_WAREHOUSE_ACCOUNT_MISSING) when any bin holds a quantity or a value; an empty one is
  -- listed only.
  SELECT COALESCE(jsonb_agg(jsonb_build_object('warehouse_id', x.id, 'code', x.code, 'bins', x.n,
           'quantity', x.q, 'stock_value', x.v,
           'status', CASE WHEN x.nonzero THEN 'CUTOVER_WAREHOUSE_ACCOUNT_MISSING' ELSE 'empty' END) ORDER BY x.code, x.id), '[]'::jsonb)
  INTO v_no_account
  FROM (SELECT w.id, w.code, count(b.id) AS n, COALESCE(sum(b.actual_qty), 0) AS q, COALESCE(sum(b.stock_value), 0) AS v,
               COALESCE(bool_or(COALESCE(b.actual_qty, 0) <> 0 OR COALESCE(b.stock_value, 0) <> 0), false) AS nonzero
        FROM public.warehouses w
        LEFT JOIN public.warehouse_gl_mapping m ON m.warehouse_id = w.id
        LEFT JOIN public.bins b ON b.warehouse_id = w.id AND b.org_id = p_org
        WHERE w.org_id = p_org AND w.inventory_account_id IS NULL AND m.stock_account IS NULL
        GROUP BY w.id, w.code) x;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_no_account) a WHERE a->>'status' = 'CUTOVER_WAREHOUSE_ACCOUNT_MISSING') THEN
    v_blocking := v_blocking || 'CUTOVER_WAREHOUSE_ACCOUNT_MISSING'::text;
  END IF;

  -- Historical rows: wardah_internal.inventory_gl_cutover_rows_214 (no session temporary table; Codex review of 306fdf01).

  WITH hrows AS MATERIALIZED (
    SELECT * FROM wardah_internal.inventory_gl_cutover_rows_214(p_org, v_cut.org_id IS NOT NULL, v_cut.cutover_seq)
  ), accts AS (
    SELECT u AS account_id FROM wardah_internal.inventory_gl_union_accounts_214(p_org) u
  ), bins AS (
    SELECT w.inventory_account_id AS acc, b.warehouse_id, b.product_id, COALESCE(b.stock_value, 0) AS v
    FROM public.bins b JOIN public.warehouses w ON w.id = b.warehouse_id WHERE b.org_id = p_org
  ), calc AS (
    SELECT a.account_id,
      COALESCE((SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
                WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = a.account_id
                  AND (v_cut.org_id IS NULL OR g.entry_date < v_cut.cutover_date)), 0) AS ledger,
      COALESCE((SELECT sum(round(b.v, 2)) FROM bins b WHERE b.acc = a.account_id), 0) AS opening,
      COALESCE((SELECT sum(b.v) FROM bins b WHERE b.acc = a.account_id), 0) AS bins_value,
      COALESCE((SELECT sum(r.svd) FROM hrows r JOIN bins b ON b.warehouse_id = r.warehouse_id AND b.product_id = r.product_id
                WHERE b.acc = a.account_id), 0) AS svd_current,
      COALESCE((SELECT sum(r.svd) FROM hrows r WHERE r.acc = a.account_id), 0) AS svd_in_force,
      COALESCE((SELECT sum(r.svd) FROM hrows r WHERE r.acc = a.account_id AND r.issue), 0) AS issues,
      COALESCE((SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
                WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = a.account_id
                  AND g.idempotency_key LIKE 'MATERIAL\_ISSUE:%'), 0) AS legacy,
      wardah_internal.inventory_gl_account_historical_214(p_org, a.account_id) AS historical,
      EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_openings_214 o WHERE o.org_id = p_org AND o.account_id = a.account_id) AS has_opening
    FROM accts a
  ), items AS (
    SELECT c.*, c.opening - c.bins_value AS bin_rounding, c.bins_value - c.svd_current AS bin_drift,
           c.svd_current - c.svd_in_force AS remap_transfer, c.issues - c.legacy AS unposted_issues
    FROM calc c
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'account_id', i.account_id, 'code', (SELECT ga.code FROM public.gl_accounts ga WHERE ga.id = i.account_id),
           'ledger', i.ledger, 'opening', i.opening, 'cutover_line', i.opening - i.ledger,
           'items', jsonb_build_object('bin_rounding', i.bin_rounding, 'bin_drift', i.bin_drift,
                                       'remap_transfer', i.remap_transfer, 'unposted_issues', i.unposted_issues,
                                       'legacy_completion_posted', i.legacy),
           'unexplained', (i.opening - i.ledger) - (i.bin_rounding + i.bin_drift + i.remap_transfer + i.unposted_issues),
           'historical', i.historical, 'has_opening', i.has_opening,
           'status', CASE WHEN v_mode = 'p2' AND NOT i.has_opening AND i.historical THEN 'CUTOVER_OPENING_MISSING'
                          WHEN (i.opening - i.ledger) - (i.bin_rounding + i.bin_drift + i.remap_transfer + i.unposted_issues) <> 0
                            THEN 'CUTOVER_UNEXPLAINED_DIFFERENCE'
                          ELSE 'explained' END) ORDER BY i.account_id), '[]'::jsonb)
  INTO v_accounts FROM items i;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_accounts) a WHERE a->>'status' = 'CUTOVER_UNEXPLAINED_DIFFERENCE') THEN
    v_blocking := v_blocking || 'CUTOVER_UNEXPLAINED_DIFFERENCE'::text;
  END IF;
  SELECT COALESCE(jsonb_agg(a->'code'), '[]'::jsonb) INTO v_missing
  FROM jsonb_array_elements(v_accounts) a WHERE a->>'status' = 'CUTOVER_OPENING_MISSING';

  -- ت8-ج: each drifting bin, with the replay of the old writer's arithmetic (inventory_gl_bin_replay_214; owner review
  -- of 4ac37173, P1: never the last row's stored stock_value). Explained only when the replay, the bin and the last row
  -- agree, every row's recorded difference is the one the arithmetic produces (review of 3a5a57ef: a forged -1.0001
  -- against an exact -1.0000 is not rounding) and the drift stays within 0.0001 per row; otherwise
  -- CUTOVER_BIN_DRIFT_UNEXPLAINED.
  WITH hrows AS MATERIALIZED (SELECT * FROM wardah_internal.inventory_gl_cutover_rows_214(p_org, v_cut.org_id IS NOT NULL, v_cut.cutover_seq))
  SELECT COALESCE(jsonb_agg(jsonb_build_object('bin_id', d.id, 'warehouse_id', d.warehouse_id, 'product_id', d.product_id,
           'stock_value', d.v, 'sum_svd', d.s, 'drift', d.v - d.s, 'rows', d.n, 'replay', d.replay,
           'last_row_stock_value', d.last_sv, 'outgoing_rows', d.out_n, 'outgoing_svd_mismatches', d.bad,
           'status', CASE WHEN d.replay = d.v AND d.last_sv = d.v AND abs(d.v - d.s) <= 0.0001 * d.n
                               AND jsonb_array_length(d.bad) = 0
                            THEN 'explained_by_old_writer'
                          ELSE 'CUTOVER_BIN_DRIFT_UNEXPLAINED' END) ORDER BY d.id), '[]'::jsonb)
  INTO v_bins
  FROM (SELECT b.id, b.warehouse_id, b.product_id, COALESCE(b.stock_value, 0) AS v,
               COALESCE((SELECT sum(r.svd) FROM hrows r WHERE r.warehouse_id = b.warehouse_id AND r.product_id = b.product_id), 0) AS s,
               (SELECT count(*) FROM hrows r WHERE r.warehouse_id = b.warehouse_id AND r.product_id = b.product_id) AS n,
               rp.replay_value AS replay, rp.outgoing_rows AS out_n, rp.svd_mismatches AS bad,
               (SELECT s.stock_value FROM public.stock_ledger_entries s
                WHERE s.org_id = p_org AND s.warehouse_id = b.warehouse_id AND s.product_id = b.product_id
                  AND (v_cut.org_id IS NULL OR s.entry_seq IS NULL OR s.entry_seq <= v_cut.cutover_seq)
                ORDER BY s.entry_seq IS NOT NULL DESC, s.entry_seq DESC, s.posting_datetime DESC, s.id DESC LIMIT 1) AS last_sv
        FROM public.bins b
        CROSS JOIN LATERAL wardah_internal.inventory_gl_bin_replay_214(p_org, b.warehouse_id, b.product_id,
                 v_cut.org_id IS NOT NULL, v_cut.cutover_seq) rp
        WHERE b.org_id = p_org) d
  WHERE d.v <> d.s;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_bins) b WHERE b->>'status' = 'CUTOVER_BIN_DRIFT_UNEXPLAINED') THEN
    v_blocking := v_blocking || 'CUTOVER_BIN_DRIFT_UNEXPLAINED'::text;
  END IF;

  -- ت8-ط: every WIP log against the net of its own movements, key by key.
  WITH k AS (
    SELECT w.id, w.mo_id, w.stage_id, w.period_start, COALESCE(w.cost_material, 0) AS stored,
           COALESCE((SELECT sum(CASE WHEN m.kind IN ('return', 'backflush_reversal') THEN -m.value ELSE m.value END)
                     FROM wardah_internal.mfg_issue_movements_207 m WHERE m.stage_wip_log_id = w.id), 0) AS rebuilt
    FROM public.stage_wip_log w WHERE w.org_id = p_org
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object('stage_wip_log_id', k.id, 'mo_id', k.mo_id, 'stage_id', k.stage_id,
           'period_start', k.period_start, 'cost_material', k.stored, 'movements_net', k.rebuilt,
           'difference', k.stored - k.rebuilt, 'status', 'CUTOVER_WIP_UNEXPLAINED') ORDER BY k.id)
           FILTER (WHERE k.stored <> k.rebuilt), '[]'::jsonb),
         jsonb_build_object('account_id', v_wip_acc,
           'ledger', COALESCE((SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
                               WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = v_wip_acc
                                 AND (v_cut.org_id IS NULL OR g.entry_date < v_cut.cutover_date)), 0),
           'opening', COALESCE(sum(round(k.stored, 2)), 0), 'cost_material', COALESCE(sum(k.stored), 0),
           'rounding', COALESCE(sum(round(k.stored, 2)), 0) - COALESCE(sum(k.stored), 0))
  INTO v_wip_keys, v_wip FROM k;
  v_wip := v_wip || jsonb_build_object('cutover_line', (v_wip->>'opening')::numeric - (v_wip->>'ledger')::numeric);
  IF jsonb_array_length(v_wip_keys) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_WIP_UNEXPLAINED'::text;
  END IF;
  IF jsonb_array_length(v_missing) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_OPENING_MISSING'::text;
  END IF;

  RETURN jsonb_build_object('org_id', p_org, 'mode', v_mode, 'cutover_date', v_date,
    'executed', CASE WHEN v_mode = 'p2' THEN jsonb_build_object('cutover_date', v_cut.cutover_date, 'cutover_seq', v_cut.cutover_seq) END,
    'ready', cardinality(v_blocking) = 0, 'blocking', to_jsonb(v_blocking),
    'unconverted_writers', v_writers, 'warehouse_sources_diverging', v_sources,
    'warehouses_without_account', v_no_account,
    'accounts', v_accounts, 'bins_drift', v_bins, 'wip', v_wip, 'wip_keys_unexplained', v_wip_keys,
    'accounts_missing_opening', v_missing);
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_cutover_report_core_214(uuid,date) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.rpc_inventory_gl_cutover_report_214(p_org_id uuid, p_cutover_date date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM public.wardah_178_assert_permission(p_org_id, 'reports.financial.read');
  RETURN wardah_internal.inventory_gl_cutover_report_core_214(p_org_id, p_cutover_date);
END
$fn$;
REVOKE ALL ON FUNCTION public.rpc_inventory_gl_cutover_report_214(uuid,date) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_inventory_gl_cutover_report_214(uuid,date) TO authenticated;

-- The cutover: explicit key only (§4.11), the gate FOR UPDATE as its first lock (§4.7.1), then the checks under it,
-- before any write. In 214 the writers gate always refuses (s2: CUTOVER_WRITERS_NOT_CONVERTED, with every other
-- blocking reason of the report in the detail), so 214 writes nothing here: the writing body (alignment rows, the
-- single cutover entry, openings, cutover_seq and the final check (ح)) comes with the migration that converts the
-- remaining writers (ت10-ب), which replaces this function by fingerprint. The organization stays in mode none.
CREATE FUNCTION public.rpc_execute_inventory_gl_cutover_214(p_org_id uuid, p_cutover_date date,
  p_classifications jsonb DEFAULT '[]'::jsonb, p_drift_classifications jsonb DEFAULT '[]'::jsonb,
  p_idempotency_key text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_key text := wardah_internal.mfg_text_norm_213(p_idempotency_key);
  v_report jsonb;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.require_explicit_grant_214(p_org_id, 'accounting.inventory_cutover.execute');
  IF p_cutover_date IS NULL OR v_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'CUTOVER_PARAMETERS_REQUIRED';
  END IF;
  PERFORM 1 FROM wardah_internal.inventory_gl_gates_214 WHERE org_id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_GATE_MISSING';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214 c WHERE c.org_id = p_org_id) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_ALREADY_EXECUTED';
  END IF;
  v_report := wardah_internal.inventory_gl_cutover_report_core_214(p_org_id, p_cutover_date);
  IF v_report->'blocking' ? 'CUTOVER_WRITERS_NOT_CONVERTED' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_WRITERS_NOT_CONVERTED',
      DETAIL = jsonb_build_object('blocking', v_report->'blocking', 'unconverted_writers', v_report->'unconverted_writers')::text;
  END IF;
  -- Unreachable in 214 (see above); refused rather than half-done if the writers gate ever opens without the body.
  RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = 'CUTOVER_EXECUTION_NOT_IN_214',
    DETAIL = (v_report->'blocking')::text;
END
$fn$;
REVOKE ALL ON FUNCTION public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text) TO authenticated;

SELECT pg_temp.m214_edit('public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])', 'RECONCILIATION',
  ARRAY[
    E'    v_sc_mo_col     TEXT;\n',
    E'    RETURN jsonb_build_object(\n        ''success'', TRUE,',
    E'        ''all_balanced'', v_inv_balanced AND v_wip_balanced\n    );\nEND;'],
  ARRAY[
    E'    v_sc_mo_col     TEXT;\n\n    -- 214 (t7)\n    v_res           JSONB;\n    v_p2            JSONB;\n',
    E'    v_res := jsonb_build_object(\n        ''success'', TRUE,',
    E'        ''all_balanced'', v_inv_balanced AND v_wip_balanced\n    );\n' ||
    E'    -- 214 (t7): after the cutover the zero-tolerance P2 reconciliation decides; no tolerance.\n' ||
    E'    v_p2 := wardah_internal.inventory_gl_recon_p2_214(v_org, p_as_of_date);\n' ||
    E'    IF v_p2 IS NOT NULL THEN\n' ||
    E'        v_res := v_res || jsonb_build_object(''method'', ''p2'', ''p2'', v_p2,\n' ||
    E'                                             ''all_balanced'', (v_p2->>''all_zero'')::boolean);\n' ||
    E'    END IF;\n    RETURN v_res;\nEND;']);

-- ---------------------------------------------------------------------------
-- Postflight.
-- ---------------------------------------------------------------------------
DO $postflight$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.assert_period_open(uuid,date)'::regprocedure)
       IS DISTINCT FROM '0ebc3215e2f69ea1d9b3aff99cd64d8a'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.rpc_create_journal_entry(jsonb)'::regprocedure)
       IS DISTINCT FROM 'e7b43a41768475b457580a216cd18ea7'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'wardah_internal.mfg_issue_capture_manual_207()'::regprocedure)
       IS DISTINCT FROM '55c427b135627cdb7961d09d7dc02923'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'wardah_internal.mfg_issue_wip_add_207(uuid,numeric)'::regprocedure)
       IS DISTINCT FROM 'd2f9ac9e6f54ab1f5b2bee803e732de2' THEN
    RAISE EXCEPTION 'M214_POSTFLIGHT_PINNED_BODY_CHANGED';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'wardah_internal.rounding_year_engine_gate_214(uuid,integer,text)'::regprocedure)
       IS DISTINCT FROM E'\nBEGIN\n  RETURN;\nEND\n' THEN
    RAISE EXCEPTION 'M214_POSTFLIGHT_ENGINE_HOOK';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'wardah_internal.rounding_year_fiscal_start_frozen_214(uuid)'::regprocedure)
       IS DISTINCT FROM E'\n  SELECT false\n' THEN
    RAISE EXCEPTION 'M214_POSTFLIGHT_Q9_HOOK';
  END IF;
  IF (SELECT count(*) FROM public.permissions WHERE permission_key IN ('inventory.warehouse_account.remap',
        'accounting.inventory_cutover.execute', 'accounting.rounding_year.close', 'accounting.rounding_year.reopen')) <> 4
     OR position('''accounting.rounding_year.reopen''' IN
                 (SELECT prosrc FROM pg_proc WHERE oid = 'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'M214_POSTFLIGHT_PERMISSIONS';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid IN (
        'wardah_internal.post_registered_period_end_entry(regclass,uuid)'::regprocedure,
        'wardah_internal.rounding_year_engine_gate_214(uuid,integer,text)'::regprocedure,
        'wardah_internal.inventory_gl_post_p2_214(uuid,text,text,text,text)'::regprocedure,
        'wardah_internal.inventory_gl_gate_take_214(uuid)'::regprocedure,
        'public.wardah_apply_stock_incoming_value_214(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)'::regprocedure)
      AND (has_function_privilege('authenticated', p.oid, 'EXECUTE') OR has_function_privilege('anon', p.oid, 'EXECUTE')
           OR has_function_privilege('service_role', p.oid, 'EXECUTE'))) THEN
    RAISE EXCEPTION 'M214_POSTFLIGHT_INTERNAL_GRANTS';
  END IF;
  IF (SELECT count(*) FROM wardah_internal.inventory_gl_gates_214) <> (SELECT count(*) FROM public.organizations)
     OR EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214)
     OR EXISTS (SELECT 1 FROM public.stock_ledger_entries WHERE gl_amount IS NOT NULL OR gl_account_id IS NOT NULL) THEN
    RAISE EXCEPTION 'M214_POSTFLIGHT_STATE';
  END IF;
END
$postflight$;

-- Final closure of every internal 214 routine, as top-level statements after all body edits (the edit helper and the
-- DO blocks run dynamic SQL, so the scanner cannot replay what happened before this point; this restates it).
REVOKE ALL ON FUNCTION
  public.wardah_apply_stock_incoming_value_214(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid),
  wardah_internal.append_only_guard_214(),
  wardah_internal.inventory_gl_account_historical_214(uuid,uuid),
  wardah_internal.inventory_gl_assert_postable_214(uuid,uuid,text),
  wardah_internal.inventory_gl_union_accounts_214(uuid),
  wardah_internal.inventory_gl_unconverted_writers_214(),
  wardah_internal.inventory_gl_assert_period_214(uuid,date),
  wardah_internal.inventory_gl_control_account_guard_214(),
  wardah_internal.inventory_gl_cutover_report_core_214(uuid,date),
  wardah_internal.inventory_gl_event_account_214(uuid,text),
  wardah_internal.inventory_gl_gate_held_214(uuid),
  wardah_internal.inventory_gl_gate_take_214(uuid),
  wardah_internal.inventory_gl_is_control_account_214(uuid,uuid),
  wardah_internal.inventory_gl_marker_held_214(text,uuid),
  wardah_internal.inventory_gl_mode_214(uuid),
  wardah_internal.inventory_gl_pending_check_214(),
  wardah_internal.inventory_gl_post_p2_214(uuid,text,text,text,text),
  wardah_internal.inventory_gl_recon_p2_214(uuid,date),
  wardah_internal.inventory_gl_sle_before_insert_214(),
  wardah_internal.inventory_gl_wip_before_update_214(),
  wardah_internal.inventory_gl_writer_begin_214(uuid,date,boolean),
  wardah_internal.period_end_registered_event_214(uuid,uuid,text,text,date),
  wardah_internal.post_registered_period_end_entry(regclass,uuid),
  wardah_internal.require_explicit_grant_214(uuid,text),
  wardah_internal.rounding_fy_end_214(uuid,integer),
  wardah_internal.rounding_fy_of_214(uuid,date),
  wardah_internal.rounding_fy_start_214(uuid,integer),
  wardah_internal.rounding_year_closed_line_guard_214(),
  wardah_internal.rounding_year_engine_gate_214(uuid,integer,text),
  wardah_internal.rounding_year_entry_forgery_guard_214(),
  wardah_internal.rounding_year_fiscal_start_frozen_214(uuid),
  wardah_internal.rounding_accounts_214(uuid),
  wardah_internal.rounding_mapping_register_214(),
  wardah_internal.rounding_year_entry_shape_214(),
  wardah_internal.rounding_year_lock_periods_214(uuid,integer,boolean),
  wardah_internal.rounding_year_state_214(uuid,integer),
  wardah_internal.seed_inventory_gl_gate_214(),
  wardah_internal.sle_gl_fields_immutable_214(),
  wardah_internal.warehouse_account_source_guard_214(),
  wardah_internal.warehouse_last_remap_date_214(uuid),
  wardah_internal.warehouse_new_account_opening_guard_214()
  FROM PUBLIC, anon, authenticated, service_role;
