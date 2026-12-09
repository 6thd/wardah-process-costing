-- 216: Inventory writers under P2 (t10-b) and the writing body of the inventory cutover.
--
-- Decisions: OPEN-212-3 decision paper (docs/db/ROUNDING_POLICY_212_3_DECISION_PAPER.md, P2, t2/t4/t5/t7/t8, t10-b), the
-- M214 design and runbook §8 (the writers gate, the cutover body deferred here, §8.4 gate wait), and the approved t10-b
-- design docs/db/INVENTORY_WRITERS_T10B_DESIGN.md (owner final approval 2026-12-09 at 295e0b8: b1-b7, reviews 1-5).
-- Runbook: docs/db/INVENTORY_WRITERS_216_RUNBOOK.md. Reference model: docs/db/inventory-writers-t10b/reference_t10b.py.
--
-- After 216:
--   1. The five stock writers that 214 left unconverted take the 214 gate (goods receipt, delivery note, adjustment
--      submit and cancel, manual movement). In mode none (before an organization's cutover) each writes exactly what it
--      wrote before (b2). In mode p2 each document writes one POSTED entry through wardah_internal.inventory_doc_post_p2_216:
--      one inventory line per warehouse account (sum of gl_amount of its own rows), the counter rounded once from the
--      exact document amount (receipt GRNI, adjustment increase) or equal to minus the inventory lines (delivery COGS,
--      adjustment decrease), the rest on ROUNDING_DIFFERENCE (b4). Manual movements are refused in p2 (b1).
--   2. Every p2 posting is registered once in wardah_internal.inventory_doc_postings_216 (with or without an entry,
--      ALL_LINES_ZERO); a matching repeat returns the first result object {posted, reason, gl_entry_id, side} without
--      writing; a pre-cutover document returns its own legacy result (side before_cutover).
--   3. Pre-cutover adjustments are not cancelled in p2 (STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER); a correction is a new
--      adjustment linked by stock_adjustments.corrects_adjustment_id.
--   4. The cutover writing body (rpc_execute_inventory_gl_cutover_214, old 5-argument signature and a 6-argument overload
--      with the gate wait): openings, one cutover entry, classifications, and the rounding components kept at 4dp in
--      wardah_internal.inventory_cutover_rounding_components_216, with three independent final checks (link, evidence,
--      sum) inside the transaction; one cutover per transaction.
--   5. The cutover report separates historical document rounding (exact replay of the old writer), manual movements
--      (blocking until classified with their SLE rows), draft entries on control accounts (blocking).
--   6. The unconverted-writer detector is the transitive closure of the call graph plus an EXECUTE check.
--
-- Replaced (each pinned by md5(prosrc); edits keep owner, ACL, SECURITY DEFINER and search_path):
--   public.rpc_post_goods_receipt(jsonb), public.rpc_post_delivery_note(jsonb), public.rpc_submit_stock_adjustment(uuid),
--   public.rpc_cancel_stock_adjustment(uuid,text), public.rpc_manual_stock_movement_v2(jsonb)       anchor edits
--   wardah_internal.inventory_gl_unconverted_writers_214(), wardah_internal.inventory_gl_cutover_report_core_214(uuid,date),
--   public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text)                           new bodies
--   CHECK inventory_gl_system_entries_214_source_check (215 text) + goods_receipt, delivery_note, stock_adjustment,
--   stock_adjustment_cancel
-- Pinned and unchanged: no 215 body; the 214 SLE trigger, control-account guard, gate, poster, recon (215 body),
-- bin replay; rpc_create_journal_entry; rpc_post_event_journal; rpc_subledger_gl_reconciliation.
-- No data change: no existing row is rewritten; no backfill. No financial activation: no organization is cut over by
-- applying 216; the cutover is a separate act with an explicit grant (accounting.inventory_cutover.execute).
-- Transaction: runner-owned; apply with psql --single-transaction.
SET LOCAL lock_timeout = '10s';

DO $preflight$
DECLARE
  v_pin record;
BEGIN
  IF to_regclass('wardah_internal.inventory_doc_postings_216') IS NOT NULL
     OR to_regclass('wardah_internal.inventory_cutover_rounding_components_216') IS NOT NULL
     OR to_regprocedure('wardah_internal.inventory_gl_cutover_execute_216(uuid,date,jsonb,jsonb,text,integer)') IS NOT NULL
     OR EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                AND table_name = 'stock_adjustments' AND column_name = 'corrects_adjustment_id') THEN
    RAISE EXCEPTION 'M216_ALREADY_APPLIED';
  END IF;
  IF to_regclass('wardah_internal.mfg_wip_stage_ledger_215') IS NULL
     OR to_regprocedure('wardah_internal.mfg_post_entry_215(uuid,date,text,text,text,text,jsonb,text,text)') IS NULL THEN
    RAISE EXCEPTION 'M216_REQUIRES_215';
  END IF;
  FOR v_pin IN SELECT * FROM (VALUES
    -- replaced (anchor edits)
    ('public.rpc_post_goods_receipt(jsonb)', '12afd017a5f78de371c4396865b3fad6', 'GOODS_RECEIPT'),
    ('public.rpc_post_delivery_note(jsonb)', '99b40348f1a8d2997a28b9890a65402f', 'DELIVERY_NOTE'),
    ('public.rpc_submit_stock_adjustment(uuid)', 'cebca460fcc145093f612b00b9b8a108', 'ADJUSTMENT_SUBMIT'),
    ('public.rpc_cancel_stock_adjustment(uuid,text)', '91159ad4275c7bd66652ad4f7b3f553e', 'ADJUSTMENT_CANCEL'),
    ('public.rpc_manual_stock_movement_v2(jsonb)', '5a6dc3f12559771694369b346f9f9e2e', 'MANUAL_MOVEMENT'),
    -- replaced (new bodies)
    ('wardah_internal.inventory_gl_unconverted_writers_214()', '5ec202f819e1510c1cea359e07e21c0a', 'UNCONVERTED_WRITERS'),
    ('wardah_internal.inventory_gl_cutover_report_core_214(uuid,date)', '1d561610a58c193c236d3c403dff8d45', 'CUTOVER_REPORT_CORE'),
    ('public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text)', 'ac9e63c2571b4a4a2049a61cc8aff627', 'CUTOVER_EXECUTE'),
    -- pinned, unchanged (read or called by 216)
    ('public.rpc_manual_stock_movement(uuid,numeric,text,uuid,text)', 'a01fb61e8e0cd31f3b3012df5f02095c', 'MANUAL_MOVEMENT_V1'),
    ('wardah_internal.inventory_gl_recon_p2_214(uuid,date)', '802bc3656be8d1aefa6dede4fb608b7f', 'RECON_P2_215'),
    ('wardah_internal.inventory_gl_sle_before_insert_214()', '3ef263b28cd5fb8f269af2dd20bf908c', 'SLE_TRIGGER'),
    ('wardah_internal.inventory_gl_control_account_guard_214()', '6d0db63518019e81b897a393c7f8bc19', 'CONTROL_GUARD'),
    ('wardah_internal.inventory_gl_writer_begin_214(uuid,date,boolean)', '56aded1ada24d23696f3ab98314be0cc', 'WRITER_BEGIN'),
    ('wardah_internal.inventory_gl_bin_replay_214(uuid,uuid,uuid,boolean,bigint)', 'f0128f85d6fd682b69078d4281cbbafb', 'BIN_REPLAY'),
    ('wardah_internal.inventory_gl_cutover_rows_214(uuid,boolean,bigint)', '6c26defba70677a956875bef7d5b1b78', 'CUTOVER_ROWS'),
    ('public.rpc_create_journal_entry(jsonb)', 'e7b43a41768475b457580a216cd18ea7', 'CREATE_JOURNAL_ENTRY'),
    ('public.rpc_post_event_journal(text,numeric,text,text,uuid,uuid,text,date)', '405a986874cba6a54b8ad1bcb6826f9c', 'POST_EVENT_JOURNAL'),
    ('wardah_internal.mfg_post_entry_215(uuid,date,text,text,text,text,jsonb,text,text)', '083101e25349d48a0d9aa9a7b8b9d432', 'MFG_POST_ENTRY'),
    ('public.rpc_inventory_gl_cutover_report_214(uuid,date)', '83fbe28a91ae424c68f366cb136d021c', 'CUTOVER_REPORT')
  ) p(sig, md5, tag) LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_pin.sig)) IS DISTINCT FROM v_pin.md5 THEN
      RAISE EXCEPTION 'M216_FROZEN_%_DRIFT', v_pin.tag;
    END IF;
  END LOOP;
  -- design §5 item 1: the second widening reads the 215 text exactly
  IF (SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = 'wardah_internal.inventory_gl_system_entries_214'::regclass
        AND conname = 'inventory_gl_system_entries_214_source_check')
     IS DISTINCT FROM 'CHECK ((source = ANY (ARRAY[''material_issue''::text, ''warehouse_remap''::text, ''inventory_cutover''::text, ''mfg_stage_posting''::text, ''mfg_fg_receipt''::text])))' THEN
    RAISE EXCEPTION 'M216_FROZEN_SYSTEM_ENTRY_SOURCE_CHECK_DRIFT';
  END IF;
  IF to_regprocedure('public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text,integer)') IS NOT NULL
     OR to_regprocedure('public.rpc_link_stock_adjustment_correction_216(uuid,uuid)') IS NOT NULL THEN
    RAISE EXCEPTION 'M216_SIGNATURE_UNEXPECTED';
  END IF;
  -- no organization may be cut over before 216: the 214 execute RPC always refused
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214) THEN
    RAISE EXCEPTION 'M216_CUTOVER_ROW_UNEXPECTED';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.permissions WHERE permission_key = 'accounting.inventory_cutover.execute') THEN
    RAISE EXCEPTION 'M216_PERMISSION_KEY_MISSING';
  END IF;
END
$preflight$;

-- Session-local edit helper (pg_temp; nothing persists), the 214/215 pattern: each anchor must occur exactly once in the
-- pinned body; the function is re-created from its own pg_get_functiondef, so owner, ACL, SECURITY DEFINER, search_path
-- and comments are kept.
CREATE FUNCTION pg_temp.m216_edit(p_sig text, p_tag text, p_old text[], p_new text[])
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
    RAISE EXCEPTION 'M216_EDIT_%_MISSING', p_tag;
  END IF;
  v_new := v_src;
  FOR i IN 1 .. cardinality(p_old) LOOP
    v_n := (length(v_new) - length(replace(v_new, p_old[i], ''))) / length(p_old[i]);
    IF v_n <> 1 THEN
      RAISE EXCEPTION 'M216_EDIT_%_ANCHOR_% (found % times)', p_tag, i, v_n;
    END IF;
    v_new := replace(v_new, p_old[i], p_new[i]);
  END LOOP;
  IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'M216_EDIT_%_DEFINITION_UNEXPECTED', p_tag;
  END IF;
  EXECUTE replace(v_def, v_src, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(p_sig)) IS DISTINCT FROM v_new THEN
    RAISE EXCEPTION 'M216_EDIT_%_NOT_WRITTEN', p_tag;
  END IF;
END
$fn$;

-- ---------------------------------------------------------------------------
-- 1. The registry source CHECK, widened a second time (design §5 item 1).
-- ---------------------------------------------------------------------------
ALTER TABLE wardah_internal.inventory_gl_system_entries_214 DROP CONSTRAINT inventory_gl_system_entries_214_source_check;
ALTER TABLE wardah_internal.inventory_gl_system_entries_214 ADD CONSTRAINT inventory_gl_system_entries_214_source_check
  CHECK (source IN ('material_issue', 'warehouse_remap', 'inventory_cutover', 'mfg_stage_posting', 'mfg_fg_receipt',
                    'goods_receipt', 'delivery_note', 'stock_adjustment', 'stock_adjustment_cancel'));

-- ---------------------------------------------------------------------------
-- 2. Tables.
-- ---------------------------------------------------------------------------
-- 2.1 One row per document posted in p2, with or without an entry (design §3.1 items 5 and 7).
CREATE TABLE wardah_internal.inventory_doc_postings_216 (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id       uuid NOT NULL REFERENCES public.organizations(id),
  source       text NOT NULL CHECK (source IN ('goods_receipt', 'delivery_note', 'stock_adjustment', 'stock_adjustment_cancel')),
  doc_id       uuid NOT NULL,
  doc_number   text,
  entry_id     uuid REFERENCES public.gl_entries(id) DEFERRABLE INITIALLY DEFERRED,
  reason       text CHECK (reason IS NULL OR reason = 'ALL_LINES_ZERO'),
  result       jsonb NOT NULL,
  counters     jsonb NOT NULL DEFAULT '[]'::jsonb,  -- [{account_id, amount}] as posted; a p2 cancellation posts their negative
  sle_ids      uuid[] NOT NULL DEFAULT '{}',
  posting_date date,
  xact         xid8 NOT NULL DEFAULT pg_catalog.pg_current_xact_id(),
  created_by   uuid,
  created_at   timestamptz NOT NULL DEFAULT now(),
  UNIQUE (org_id, source, doc_id),
  CHECK ((entry_id IS NULL) = (reason IS NOT NULL))
);

-- 2.2 One row per executed cutover; at most one per organization and one per transaction (owner 2026-12-09).
CREATE TABLE wardah_internal.inventory_cutover_runs_216 (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id          uuid NOT NULL UNIQUE REFERENCES public.organizations(id),
  xact            xid8 NOT NULL UNIQUE DEFAULT pg_catalog.pg_current_xact_id(),
  cutover_date    date NOT NULL,
  cutover_seq     bigint,
  entry_id        uuid REFERENCES public.gl_entries(id) DEFERRABLE INITIALLY DEFERRED,
  idempotency_key text NOT NULL,
  -- the fingerprint of the financial request (date, classifications with their amounts and sources): the same key
  -- replays only the same request (owner review of 2026-12-09 20:04Z, P2-2)
  request_hash    text NOT NULL CHECK (request_hash ~ '^[0-9a-f]{32}$'),
  lock_wait_ms    integer NOT NULL CHECK (lock_wait_ms BETWEEN 1 AND 30000),
  result          jsonb NOT NULL DEFAULT '{}'::jsonb,
  executed_by     uuid,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, org_id),
  UNIQUE (id, xact),
  FOREIGN KEY (org_id) REFERENCES wardah_internal.inventory_gl_cutover_214(org_id) DEFERRABLE INITIALLY DEFERRED
);

-- 2.3 Rounding components of the cutover rounding line, at 4dp (design §4.1أ; owner reviews 3-5 and 2026-12-09).
CREATE TABLE wardah_internal.inventory_cutover_rounding_components_216 (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id       uuid NOT NULL,
  cutover_id   uuid NOT NULL,
  entry_id     uuid REFERENCES public.gl_entries(id) DEFERRABLE INITIALLY DEFERRED,
  kind         text NOT NULL CHECK (kind IN ('opening_rounding', 'historical_document', 'manual_remainder',
                                             'wip_opening_rounding', 'bin_drift', 'issue_value_difference',
                                             'opening_entry_remainder')),
  source_ref   text NOT NULL CHECK (length(btrim(source_ref)) > 0),
  sle_ids      uuid[] NOT NULL DEFAULT '{}',
  -- 4dp for the inventory kinds (bins.stock_value and stock_value_difference are numeric(20,4)); 6dp for the two WIP
  -- kinds, whose source stage_wip_log.cost_material is numeric(18,6) (finding reported with the implementation)
  amount       numeric NOT NULL CHECK (amount <> 0 AND amount = round(amount,
                 CASE WHEN kind IN ('wip_opening_rounding', 'issue_value_difference') THEN 6 ELSE 4 END)),
  created_xact xid8 NOT NULL DEFAULT pg_catalog.pg_current_xact_id(),
  created_at   timestamptz NOT NULL DEFAULT now(),
  CHECK (kind IN ('opening_rounding', 'wip_opening_rounding', 'bin_drift', 'issue_value_difference')
         OR cardinality(sle_ids) > 0),
  -- deferred, so that the final check (c) names a wrong link first (CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH); they
  -- still hold at commit whatever wrote the row
  FOREIGN KEY (cutover_id, org_id) REFERENCES wardah_internal.inventory_cutover_runs_216(id, org_id) DEFERRABLE INITIALLY DEFERRED,
  FOREIGN KEY (cutover_id, created_xact) REFERENCES wardah_internal.inventory_cutover_runs_216(id, xact) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX inventory_cutover_rounding_components_216_cutover ON wardah_internal.inventory_cutover_rounding_components_216(cutover_id);
CREATE INDEX inventory_cutover_rounding_components_216_xact ON wardah_internal.inventory_cutover_rounding_components_216(created_xact);

-- 2.4 Classifications of historical manual movements, naming their SLE rows (design §4.3أ).
CREATE TABLE wardah_internal.inventory_cutover_manual_classifications_216 (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id             uuid NOT NULL REFERENCES public.organizations(id),
  cutover_id         uuid NOT NULL REFERENCES wardah_internal.inventory_cutover_runs_216(id) DEFERRABLE INITIALLY DEFERRED,
  control_account_id uuid NOT NULL REFERENCES public.gl_accounts(id),
  account_id         uuid NOT NULL REFERENCES public.gl_accounts(id),
  amount             numeric(18,2) NOT NULL,
  sle_ids            uuid[] NOT NULL CHECK (cardinality(sle_ids) > 0),
  reason             text NOT NULL,
  approved_by        uuid,
  created_at         timestamptz NOT NULL DEFAULT now()
);

-- 2.4a Attestations (owner decisions of 2026-12-09 20:04Z): evidence that explains historical rows without a line on
-- another account.
--   opening_entry:   rows with no replayed source (e.g. 'Opening Stock') whose value an earlier posted entry, named here,
--                    already carried to their control account; an entry carries one attestation (UNIQUE entry_id);
--   document_writer: the writer of a historical delivery whose rows both writer arithmetics reproduce while the entry
--                    amounts differ (P1-1), named with independent evidence; never chosen by the entry under audit.
CREATE TABLE wardah_internal.inventory_cutover_attestations_216 (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id             uuid NOT NULL REFERENCES public.organizations(id),
  cutover_id         uuid NOT NULL REFERENCES wardah_internal.inventory_cutover_runs_216(id) DEFERRABLE INITIALLY DEFERRED,
  kind               text NOT NULL CHECK (kind IN ('opening_entry', 'document_writer')),
  control_account_id uuid REFERENCES public.gl_accounts(id),
  entry_id           uuid UNIQUE REFERENCES public.gl_entries(id),
  amount             numeric(18,2),
  sle_ids            uuid[] NOT NULL DEFAULT '{}',
  source             text,
  doc_id             uuid,
  writer             text CHECK (writer IS NULL OR writer IN ('pre_214', '214')),
  evidence           text,
  reason             text NOT NULL CHECK (length(btrim(reason)) > 0),
  approved_by        uuid,
  created_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (org_id, source, doc_id),
  CHECK ((kind = 'opening_entry' AND entry_id IS NOT NULL AND control_account_id IS NOT NULL AND amount IS NOT NULL
          AND cardinality(sle_ids) > 0)
         OR (kind = 'document_writer' AND source = 'delivery_note' AND doc_id IS NOT NULL AND writer IS NOT NULL
             AND length(btrim(COALESCE(evidence, ''))) > 0))
);

-- The five tables are append-only through their own guard (the 214 message, so callers see one code), ENABLE ALWAYS:
-- session_replication_role does not switch them off. A 216 function, so the 214 guard triggers stay as 214 left them.
CREATE FUNCTION wardah_internal.inventory_append_only_guard_216()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $fn$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_HISTORY_APPEND_ONLY: ' || TG_TABLE_NAME;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_append_only_guard_216() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER inventory_doc_postings_216_append_only BEFORE UPDATE OR DELETE ON wardah_internal.inventory_doc_postings_216
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
CREATE TRIGGER inventory_doc_postings_216_no_truncate BEFORE TRUNCATE ON wardah_internal.inventory_doc_postings_216
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
ALTER TABLE wardah_internal.inventory_doc_postings_216 ENABLE ALWAYS TRIGGER inventory_doc_postings_216_append_only;
ALTER TABLE wardah_internal.inventory_doc_postings_216 ENABLE ALWAYS TRIGGER inventory_doc_postings_216_no_truncate;
REVOKE ALL ON wardah_internal.inventory_doc_postings_216 FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER inventory_cutover_runs_216_append_only BEFORE UPDATE OR DELETE ON wardah_internal.inventory_cutover_runs_216
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
CREATE TRIGGER inventory_cutover_runs_216_no_truncate BEFORE TRUNCATE ON wardah_internal.inventory_cutover_runs_216
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
ALTER TABLE wardah_internal.inventory_cutover_runs_216 ENABLE ALWAYS TRIGGER inventory_cutover_runs_216_append_only;
ALTER TABLE wardah_internal.inventory_cutover_runs_216 ENABLE ALWAYS TRIGGER inventory_cutover_runs_216_no_truncate;
REVOKE ALL ON wardah_internal.inventory_cutover_runs_216 FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER inventory_cutover_rounding_components_216_append_only BEFORE UPDATE OR DELETE ON wardah_internal.inventory_cutover_rounding_components_216
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
CREATE TRIGGER inventory_cutover_rounding_components_216_no_truncate BEFORE TRUNCATE ON wardah_internal.inventory_cutover_rounding_components_216
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
ALTER TABLE wardah_internal.inventory_cutover_rounding_components_216 ENABLE ALWAYS TRIGGER inventory_cutover_rounding_components_216_append_only;
ALTER TABLE wardah_internal.inventory_cutover_rounding_components_216 ENABLE ALWAYS TRIGGER inventory_cutover_rounding_components_216_no_truncate;
REVOKE ALL ON wardah_internal.inventory_cutover_rounding_components_216 FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER inventory_cutover_manual_classifications_216_append_only BEFORE UPDATE OR DELETE ON wardah_internal.inventory_cutover_manual_classifications_216
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
CREATE TRIGGER inventory_cutover_manual_classifications_216_no_truncate BEFORE TRUNCATE ON wardah_internal.inventory_cutover_manual_classifications_216
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
ALTER TABLE wardah_internal.inventory_cutover_manual_classifications_216 ENABLE ALWAYS TRIGGER inventory_cutover_manual_classifications_216_append_only;
ALTER TABLE wardah_internal.inventory_cutover_manual_classifications_216 ENABLE ALWAYS TRIGGER inventory_cutover_manual_classifications_216_no_truncate;
REVOKE ALL ON wardah_internal.inventory_cutover_manual_classifications_216 FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER inventory_cutover_attestations_216_append_only BEFORE UPDATE OR DELETE ON wardah_internal.inventory_cutover_attestations_216
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
CREATE TRIGGER inventory_cutover_attestations_216_no_truncate BEFORE TRUNCATE ON wardah_internal.inventory_cutover_attestations_216
  FOR EACH STATEMENT EXECUTE FUNCTION wardah_internal.inventory_append_only_guard_216();
ALTER TABLE wardah_internal.inventory_cutover_attestations_216 ENABLE ALWAYS TRIGGER inventory_cutover_attestations_216_append_only;
ALTER TABLE wardah_internal.inventory_cutover_attestations_216 ENABLE ALWAYS TRIGGER inventory_cutover_attestations_216_no_truncate;
REVOKE ALL ON wardah_internal.inventory_cutover_attestations_216 FROM PUBLIC, anon, authenticated, service_role;

-- 2.5 created_xact is the writing transaction, enforced by the database (owner 2026-12-09), not by its default alone.
-- An AFTER ROW trigger sees the row as finally written, after every BEFORE trigger (a test trigger or any other); a
-- forged value refuses the statement. The run table carries the same rule. ENABLE ALWAYS: session_replication_role
-- does not switch them off.
CREATE FUNCTION wardah_internal.inventory_cutover_xact_guard_216()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_x xid8;
BEGIN
  -- separate statements: each is planned against its own table's row type
  IF TG_TABLE_NAME = 'inventory_cutover_runs_216' THEN
    v_x := NEW.xact;
  ELSE
    v_x := NEW.created_xact;
  END IF;
  IF v_x IS DISTINCT FROM pg_catalog.pg_current_xact_id() THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = CASE TG_TABLE_NAME WHEN 'inventory_cutover_runs_216' THEN 'CUTOVER_RUN_XACT_FORGED'
                                   ELSE 'CUTOVER_ROUNDING_COMPONENT_XACT_FORGED' END;
  END IF;
  RETURN NULL;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_cutover_xact_guard_216() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_inventory_cutover_rounding_components_216_xact
  AFTER INSERT ON wardah_internal.inventory_cutover_rounding_components_216
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_cutover_xact_guard_216();
CREATE TRIGGER zz_inventory_cutover_runs_216_xact
  AFTER INSERT ON wardah_internal.inventory_cutover_runs_216
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.inventory_cutover_xact_guard_216();
ALTER TABLE wardah_internal.inventory_cutover_rounding_components_216 ENABLE ALWAYS TRIGGER zz_inventory_cutover_rounding_components_216_xact;
ALTER TABLE wardah_internal.inventory_cutover_runs_216 ENABLE ALWAYS TRIGGER zz_inventory_cutover_runs_216_xact;

-- ---------------------------------------------------------------------------
-- 3. Posting helpers (design §3.1).
-- ---------------------------------------------------------------------------
-- 3.1 One account of an event mapping, by side (214's inventory_gl_event_account_214 reads the debit side only).
CREATE FUNCTION wardah_internal.inventory_doc_event_account_216(p_org uuid, p_event text, p_side text)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $fn$
  SELECT a.id FROM public.gl_event_mappings m
  JOIN public.gl_accounts a ON a.org_id = m.org_id
   AND a.code = CASE p_side WHEN 'debit' THEN m.debit_account_code WHEN 'credit' THEN m.credit_account_code END
  WHERE m.org_id = p_org AND m.event_code = p_event AND m.work_center_code IS NULL AND m.is_active IS TRUE
  ORDER BY m.id
  LIMIT 1
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_doc_event_account_216(uuid, text, text) FROM PUBLIC, anon, authenticated, service_role;

-- 3.2 The SLE rows of one document: the voucher type of each source.
CREATE FUNCTION wardah_internal.inventory_doc_voucher_type_216(p_source text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path TO ''
AS $fn$
  SELECT CASE p_source WHEN 'goods_receipt' THEN 'Goods Receipt' WHEN 'delivery_note' THEN 'Delivery Note'
                       WHEN 'stock_adjustment' THEN 'Stock Adjustment'
                       WHEN 'stock_adjustment_cancel' THEN 'Stock Adjustment Reversal' END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_doc_voucher_type_216(text) FROM PUBLIC, anon, authenticated, service_role;

-- 3.3 The side of the cutover of one document (design §4.0: historical = entry_seq IS NULL OR entry_seq <= cutover_seq).
-- 'none' before the organization's cutover; 'p2' when the document is registered or all its rows are after the
-- cutover; 'before_cutover' when all its rows are historical, or it has no row and no register row (every p2 posting
-- is registered, also without rows). Mixed rows: INVENTORY_DOC_SPANS_CUTOVER (defensive: the gate makes it impossible).
CREATE FUNCTION wardah_internal.inventory_doc_side_216(p_org uuid, p_source text, p_doc uuid)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_seq bigint;
  v_hist int;
  v_new int;
BEGIN
  SELECT c.cutover_seq INTO v_seq FROM wardah_internal.inventory_gl_cutover_214 c WHERE c.org_id = p_org;
  IF NOT FOUND THEN
    RETURN 'none';
  END IF;
  SELECT count(*) FILTER (WHERE s.entry_seq IS NULL OR s.entry_seq <= v_seq),
         count(*) FILTER (WHERE s.entry_seq IS NOT NULL AND s.entry_seq > v_seq)
  INTO v_hist, v_new
  FROM public.stock_ledger_entries s
  WHERE s.org_id = p_org AND s.voucher_type = wardah_internal.inventory_doc_voucher_type_216(p_source) AND s.voucher_id = p_doc;
  IF v_hist > 0 AND v_new > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DOC_SPANS_CUTOVER: ' || p_source || ' ' || p_doc::text;
  END IF;
  IF v_new > 0 OR EXISTS (SELECT 1 FROM wardah_internal.inventory_doc_postings_216 r
                          WHERE r.org_id = p_org AND r.source = p_source AND r.doc_id = p_doc) THEN
    RETURN 'p2';
  END IF;
  RETURN 'before_cutover';
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_doc_side_216(uuid, text, uuid) FROM PUBLIC, anon, authenticated, service_role;

-- 3.4 The result object of a writer's existing replay branch (design §3.1 item 5, review 3). Reads only, writes nothing,
-- takes no gate. Before the organization's cutover: '{}' (the writer's JSON as before, b2).
CREATE FUNCTION wardah_internal.inventory_doc_replay_result_216(p_org uuid, p_source text, p_doc uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_side text := wardah_internal.inventory_doc_side_216(p_org, p_source, p_doc);
  v_result jsonb;
  v_entry uuid;
BEGIN
  IF v_side = 'none' THEN
    RETURN '{}'::jsonb;
  END IF;
  SELECT r.result INTO v_result FROM wardah_internal.inventory_doc_postings_216 r
  WHERE r.org_id = p_org AND r.source = p_source AND r.doc_id = p_doc;
  IF FOUND THEN
    RETURN v_result;
  END IF;
  IF v_side = 'p2' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DOC_REGISTER_MISSING: ' || p_source || ' ' || p_doc::text;
  END IF;
  -- before the cutover: the document's own legacy entry, if any
  v_entry := CASE p_source
    WHEN 'goods_receipt' THEN (SELECT g.id FROM public.gl_entries g WHERE g.org_id = p_org AND g.idempotency_key = 'GR_RECEIPT:' || p_doc::text)
    WHEN 'delivery_note' THEN (SELECT g.id FROM public.gl_entries g WHERE g.org_id = p_org AND g.idempotency_key = 'COGS_DELIVERY:' || p_doc::text)
    WHEN 'stock_adjustment' THEN (SELECT a.canonical_gl_entry_id FROM public.stock_adjustments a WHERE a.id = p_doc)
    WHEN 'stock_adjustment_cancel' THEN (SELECT a.canonical_reversal_gl_entry_id FROM public.stock_adjustments a WHERE a.id = p_doc)
  END;
  RETURN jsonb_build_object('posted', v_entry IS NOT NULL,
                            'reason', CASE WHEN v_entry IS NULL THEN 'ALL_LINES_ZERO' END,
                            'gl_entry_id', v_entry, 'side', 'before_cutover');
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_doc_replay_result_216(uuid, text, uuid) FROM PUBLIC, anon, authenticated, service_role;

-- 3.5 The p2 entry of one document (design §3.1 item 3, §3.2-3.5; b4). Called by the five converted writers only (no
-- grant). p_counters: [{account_id, role, amount}] with a signed 2dp amount (debit +), or [{account_id, role, balance}]
-- with balance 'all' (minus every inventory line of the document) or 'outgoing' (minus the inventory lines of its
-- outgoing rows). Consumes the pending rows of the document's own SLE rows only; any other pending row of the
-- transaction refuses (INVENTORY_DOC_FOREIGN_PENDING). One register row per document, with or without an entry.
CREATE FUNCTION wardah_internal.inventory_doc_post_p2_216(p_org uuid, p_source text, p_doc uuid, p_doc_number text,
                                                          p_date date, p_counters jsonb, p_key text, p_reference_type text,
                                                          p_description text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_x xid8 := pg_catalog.pg_current_xact_id();
  v_vtype text := wardah_internal.inventory_doc_voucher_type_216(p_source);
  v_own uuid[];
  v_dates int;
  v_lines jsonb := '[]'::jsonb;
  v_counters jsonb := '[]'::jsonb;
  v_sum numeric := 0;
  v_amount numeric;
  v_round numeric;
  v_round_acc uuid;
  v_r record;
  v_c jsonb;
  v_res jsonb;
  v_entry uuid;
  v_result jsonb;
BEGIN
  IF v_vtype IS NULL OR p_doc IS NULL OR p_date IS NULL OR p_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'INVENTORY_DOC_POSTING_INVALID';
  END IF;
  IF wardah_internal.inventory_gl_mode_214(p_org) <> 'p2' OR NOT wardah_internal.inventory_gl_gate_held_214(p_org) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_GATE_NOT_HELD';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_doc_postings_216 r
             WHERE r.org_id = p_org AND r.source = p_source AND r.doc_id = p_doc) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DOC_ALREADY_POSTED: ' || p_source || ' ' || p_doc::text;
  END IF;
  SELECT COALESCE(array_agg(p.sle_id ORDER BY p.id), '{}'::uuid[]), count(DISTINCT p.posting_date)
  INTO v_own, v_dates
  FROM wardah_internal.inventory_gl_pending_214 p JOIN public.stock_ledger_entries s ON s.id = p.sle_id
  WHERE p.xact = v_x AND p.org_id = p_org AND p.kind = 'sle' AND s.voucher_type = v_vtype AND s.voucher_id = p_doc;
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214 p
             WHERE p.xact = v_x AND (p.kind <> 'sle' OR p.org_id <> p_org OR NOT (p.sle_id = ANY (v_own)))) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DOC_FOREIGN_PENDING';
  END IF;
  IF v_dates > 1 OR EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_pending_214 p
                            WHERE p.xact = v_x AND p.sle_id = ANY (v_own) AND p.posting_date <> p_date) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DOC_DATE_MISMATCH';
  END IF;
  PERFORM wardah_internal.inventory_gl_assert_period_214(p_org, p_date);

  -- inventory lines: one per warehouse account, the sum of gl_amount of the document's own rows
  FOR v_r IN
    SELECT p.account_id, sum(p.amount) AS amount FROM wardah_internal.inventory_gl_pending_214 p
    WHERE p.xact = v_x AND p.sle_id = ANY (v_own) GROUP BY p.account_id ORDER BY p.account_id
  LOOP
    v_sum := v_sum + v_r.amount;
    IF v_r.amount <> 0 THEN
      v_lines := v_lines || jsonb_build_object('account_id', v_r.account_id, 'debit', GREATEST(v_r.amount, 0),
                                               'credit', GREATEST(-v_r.amount, 0), 'description', 'inventory');
    END IF;
  END LOOP;

  -- counters: never a control account (they would vanish inside the reconciliation)
  FOR v_c IN SELECT value FROM jsonb_array_elements(COALESCE(p_counters, '[]'::jsonb)) LOOP
    IF NULLIF(v_c->>'account_id', '') IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DOC_COUNTER_ACCOUNT_MISSING: ' || COALESCE(v_c->>'role', '');
    END IF;
    IF wardah_internal.inventory_gl_is_control_account_214(p_org, (v_c->>'account_id')::uuid)
       OR (v_c->>'account_id')::uuid = wardah_internal.inventory_gl_event_account_214(p_org, 'ROUNDING_DIFFERENCE') THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DOC_COUNTER_IS_CONTROL_ACCOUNT: ' || COALESCE(v_c->>'role', '');
    END IF;
    v_amount := CASE v_c->>'balance'
      WHEN 'all' THEN -(SELECT COALESCE(sum(p.amount), 0) FROM wardah_internal.inventory_gl_pending_214 p
                        WHERE p.xact = v_x AND p.sle_id = ANY (v_own))
      WHEN 'outgoing' THEN -(SELECT COALESCE(sum(p.amount), 0) FROM wardah_internal.inventory_gl_pending_214 p
                             JOIN public.stock_ledger_entries s ON s.id = p.sle_id
                             WHERE p.xact = v_x AND p.sle_id = ANY (v_own) AND s.actual_qty < 0)
      ELSE (v_c->>'amount')::numeric END;
    IF v_amount IS NULL OR v_amount <> round(v_amount, 2) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'INVENTORY_DOC_COUNTER_NOT_HALALA: ' || COALESCE(v_c->>'role', '');
    END IF;
    v_counters := v_counters || jsonb_build_object('account_id', v_c->>'account_id', 'role', v_c->>'role', 'amount', v_amount);
    v_sum := v_sum + v_amount;
    IF v_amount <> 0 THEN
      v_lines := v_lines || jsonb_build_object('account_id', v_c->>'account_id', 'debit', GREATEST(v_amount, 0),
                                               'credit', GREATEST(-v_amount, 0), 'description', COALESCE(v_c->>'role', 'counter'));
    END IF;
  END LOOP;

  v_round := -v_sum;
  IF v_round <> 0 THEN
    v_round_acc := wardah_internal.inventory_gl_event_account_214(p_org, 'ROUNDING_DIFFERENCE');
    IF v_round_acc IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'ROUNDING_DIFFERENCE_MAPPING_MISSING';
    END IF;
    v_lines := v_lines || jsonb_build_object('account_id', v_round_acc, 'debit', GREATEST(v_round, 0),
                                             'credit', GREATEST(-v_round, 0), 'description', 'rounding');
  END IF;

  -- the document's own pending rows only; the gate marker goes with them (a later writer takes it again)
  DELETE FROM wardah_internal.inventory_gl_pending_214 p WHERE p.xact = v_x AND p.sle_id = ANY (v_own);
  DELETE FROM wardah_internal.inventory_gl_txn_markers_214 m WHERE m.xact = v_x AND m.kind = 'gate' AND m.org_id = p_org;

  IF jsonb_array_length(v_lines) = 0 THEN
    -- ALL_LINES_ZERO (214 contract): no entry; registered once and audited (design §3.1 item 7)
    v_result := jsonb_build_object('posted', false, 'reason', 'ALL_LINES_ZERO', 'gl_entry_id', NULL, 'side', 'p2');
    INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
    VALUES (p_org, auth.uid(), 'inventory_doc_all_lines_zero', p_source, p_doc::text,
            jsonb_build_object('doc_number', p_doc_number, 'posting_date', p_date,
              'rows', (SELECT COALESCE(jsonb_agg(jsonb_build_object('sle_id', s.id, 'stock_value_difference', s.stock_value_difference)
                                                 ORDER BY s.entry_seq), '[]'::jsonb)
                       FROM public.stock_ledger_entries s WHERE s.id = ANY (v_own))),
            jsonb_build_object('source', 'inventory_doc_post_p2_216', 'migration', 216));
  ELSE
    FOR v_r IN SELECT DISTINCT (l->>'account_id')::uuid AS account_id, l->>'description' AS role
               FROM jsonb_array_elements(v_lines) l ORDER BY 1, 2 LOOP
      PERFORM wardah_internal.inventory_gl_assert_postable_214(p_org, v_r.account_id, v_r.role);
    END LOOP;
    v_res := public.rpc_create_journal_entry(jsonb_build_object(
      'org_id', p_org, 'entry_date', p_date, 'idempotency_key', p_key,
      'reference_type', p_reference_type, 'reference_number', p_doc_number,
      'description', p_description, 'lines', v_lines, 'auto_post', true));
    IF COALESCE((v_res->>'duplicate')::boolean, false) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_DOC_ALREADY_POSTED: ' || p_key;
    END IF;
    v_entry := (v_res->>'entry_id')::uuid;
    INSERT INTO wardah_internal.inventory_gl_system_entries_214(entry_id, org_id, source, source_ref)
    VALUES (v_entry, p_org, p_source, p_doc::text);
    IF v_round <> 0 THEN
      INSERT INTO wardah_internal.inventory_gl_rounding_sources_214(org_id, entry_id, amount, sle_ids)
      VALUES (p_org, v_entry, v_round, v_own);
      INSERT INTO wardah_internal.rounding_accounts_used_214(org_id, account_id, source)
      VALUES (p_org, v_round_acc, 'posting') ON CONFLICT DO NOTHING;
    END IF;
    v_result := jsonb_build_object('posted', true, 'reason', NULL, 'gl_entry_id', v_entry, 'side', 'p2');
  END IF;
  INSERT INTO wardah_internal.inventory_doc_postings_216(org_id, source, doc_id, doc_number, entry_id, reason, result,
                                                         counters, sle_ids, posting_date, created_by)
  VALUES (p_org, p_source, p_doc, p_doc_number, v_entry, v_result->>'reason', v_result, v_counters, v_own, p_date, auth.uid());
  RETURN v_result;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_doc_post_p2_216(uuid, text, uuid, text, date, jsonb, text, text, text)
  FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 4. The five writers (anchor edits on the pinned bodies). Mode none: the old path, unchanged (b2).
-- ---------------------------------------------------------------------------
-- 4.1 Goods receipt (§3.2): gate after the existing replay branch (the advisory lock and the replay stay first, as
-- before; the cutover never takes that advisory lock), before the purchase order and product locks.
SELECT pg_temp.m216_edit('public.rpc_post_goods_receipt(jsonb)', 'GOODS_RECEIPT',
  ARRAY[
    E'  v_locked_products uuid[];\nBEGIN',
    E'      RETURN jsonb_build_object(\n        ''success'',true,\n        ''goods_receipt_id'',v_existing_id,',
    E'  v_vendor_id:=NULLIF(p_payload->>''vendor_id'','''')::uuid;\n',
    E'  IF v_total>0 THEN\n    PERFORM public.rpc_post_event_journal(\n      ''GR_RECEIPT'',',
    E'    ''quality_aware_contract'',true\n  );\nEND;'
  ],
  ARRAY[
    E'  v_locked_products uuid[];\n  v_mode_216 text;\n  v_doc_216 jsonb;\n  v_grni_216 uuid;\nBEGIN',
    E'      -- 216: the result object of the first call (register, or the document itself before the cutover)\n'
    || E'      RETURN wardah_internal.inventory_doc_replay_result_216(v_org, ''goods_receipt'', v_existing_id) || jsonb_build_object(\n'
    || E'        ''success'',true,\n        ''goods_receipt_id'',v_existing_id,',
    E'  -- 216 (t10-b): the inventory GL gate, before the purchase order and product locks; mode none keeps the old path\n'
    || E'  v_mode_216:=wardah_internal.inventory_gl_writer_begin_214(v_org,\n'
    || E'    wardah_internal.org_posting_date_212(v_org,NULLIF(p_payload->>''receipt_date'','''')::date));\n'
    || E'  v_vendor_id:=NULLIF(p_payload->>''vendor_id'','''')::uuid;\n',
    E'  IF v_mode_216=''p2'' THEN\n'
    || E'    -- one posted entry: inventory per warehouse account, GRNI = round2 of the exact accepted amount (rounded once)\n'
    || E'    v_grni_216:=wardah_internal.inventory_doc_event_account_216(v_org,''GR_RECEIPT'',''credit'');\n'
    || E'    IF v_grni_216 IS NULL AND v_total<>0 THEN\n'
    || E'      RAISE EXCEPTION USING ERRCODE=''55000'', MESSAGE=''GR_RECEIPT_MAPPING_MISSING'';\n'
    || E'    END IF;\n'
    || E'    v_doc_216:=wardah_internal.inventory_doc_post_p2_216(v_org,''goods_receipt'',v_gr_id,v_gr_number,v_recv_date,\n'
    || E'      CASE WHEN v_total<>0 THEN jsonb_build_array(jsonb_build_object(''account_id'',v_grni_216,''role'',''grni'',''amount'',-round(v_total,2)))\n'
    || E'           ELSE ''[]''::jsonb END,\n'
    || E'      ''GR_RECEIPT:''||v_gr_id::text,''GOODS_RECEIPT'',''استلام بضاعة ''||v_gr_number);\n'
    || E'  ELSIF v_total>0 THEN\n    PERFORM public.rpc_post_event_journal(\n      ''GR_RECEIPT'',',
    E'    ''quality_aware_contract'',true\n  ) || COALESCE(v_doc_216,''{}''::jsonb);\nEND;'
  ]);

-- 4.2 Delivery note (§3.3): gate after the replay branch, before the invoice and product locks. COGS = minus the
-- inventory lines (no document price, nothing to round).
SELECT pg_temp.m216_edit('public.rpc_post_delivery_note(jsonb)', 'DELIVERY_NOTE',
  ARRAY[
    E'  v_locked_products uuid[];\nBEGIN',
    E'      RETURN jsonb_build_object(''success'',true,''delivery_id'',v_existing_id,',
    E'  SELECT customer_id INTO v_inv_customer FROM public.sales_invoices WHERE id=v_invoice_id AND org_id=v_org FOR UPDATE;',
    E'  IF v_total_cogs>0 THEN PERFORM public.rpc_post_event_journal(''COGS_DELIVERY'',v_total_cogs,',
    E'''warnings'',''[]''::jsonb);\nEND;'
  ],
  ARRAY[
    E'  v_locked_products uuid[];\n  v_mode_216 text;\n  v_doc_216 jsonb;\n  v_cogs_216 uuid;\nBEGIN',
    E'      -- 216: the result object of the first call\n'
    || E'      RETURN wardah_internal.inventory_doc_replay_result_216(v_org, ''delivery_note'', v_existing_id) || jsonb_build_object(''success'',true,''delivery_id'',v_existing_id,',
    E'  -- 216 (t10-b): the inventory GL gate, before the invoice and product locks; mode none keeps the old path\n'
    || E'  v_mode_216:=wardah_internal.inventory_gl_writer_begin_214(v_org,v_date);\n'
    || E'  SELECT customer_id INTO v_inv_customer FROM public.sales_invoices WHERE id=v_invoice_id AND org_id=v_org FOR UPDATE;',
    E'  IF v_mode_216=''p2'' THEN\n'
    || E'    v_cogs_216:=wardah_internal.inventory_doc_event_account_216(v_org,''COGS_DELIVERY'',''debit'');\n'
    || E'    IF v_cogs_216 IS NULL THEN\n'
    || E'      RAISE EXCEPTION USING ERRCODE=''55000'', MESSAGE=''COGS_DELIVERY_MAPPING_MISSING'';\n'
    || E'    END IF;\n'
    || E'    v_doc_216:=wardah_internal.inventory_doc_post_p2_216(v_org,''delivery_note'',v_dn_id,v_dn_number,v_date,\n'
    || E'      jsonb_build_array(jsonb_build_object(''account_id'',v_cogs_216,''role'',''cogs'',''balance'',''all'')),\n'
    || E'      ''COGS_DELIVERY:''||v_dn_id::text,''DELIVERY_NOTE'',''تكلفة بضاعة مباعة - ''||v_dn_number);\n'
    || E'  ELSIF v_total_cogs>0 THEN PERFORM public.rpc_post_event_journal(''COGS_DELIVERY'',v_total_cogs,',
    E'''warnings'',''[]''::jsonb) || COALESCE(v_doc_216,''{}''::jsonb);\nEND;'
  ]);

-- 4.3 Adjustment submit (§3.4): the adjustment row lock and the SUBMITTED replay stay first (the cutover never locks
-- adjustments), then the gate, before the item and product locks. No netting: increase counter = round2 of the exact
-- document amount; decrease counter = minus the inventory lines of the outgoing rows.
SELECT pg_temp.m216_edit('public.rpc_submit_stock_adjustment(uuid)', 'ADJUSTMENT_SUBMIT',
  ARRAY[
    E'  v_locked_products uuid[];\nBEGIN',
    E'      ''gl_entry_id'', v_adj.canonical_gl_entry_id\n    );',
    E'  IF v_adj.status <> ''DRAFT'' THEN RAISE EXCEPTION ''ADJUSTMENT_NOT_DRAFT''; END IF;\n',
    E'  v_amount := abs(v_signed_value);\n  IF v_amount > 0 THEN',
    E'    ''gl_entry_id'', NULLIF(v_gl ->> ''entry_id'', '''')::uuid\n  );\nEND;'
  ],
  ARRAY[
    E'  v_locked_products uuid[];\n  v_mode_216 text;\n  v_doc_216 jsonb;\n  v_inc_216 numeric;\n  v_counters_216 jsonb := ''[]''::jsonb;\nBEGIN',
    E'      ''gl_entry_id'', v_adj.canonical_gl_entry_id\n    ) || wardah_internal.inventory_doc_replay_result_216(v_adj.org_id, ''stock_adjustment'', v_adj.id);',
    E'  IF v_adj.status <> ''DRAFT'' THEN RAISE EXCEPTION ''ADJUSTMENT_NOT_DRAFT''; END IF;\n'
    || E'  -- 216 (t10-b): the inventory GL gate, before the item and product locks; mode none keeps the old path\n'
    || E'  v_mode_216 := wardah_internal.inventory_gl_writer_begin_214(v_adj.org_id,\n'
    || E'    wardah_internal.org_posting_date_212(v_adj.org_id, v_adj.posting_date));\n',
    E'  v_amount := abs(v_signed_value);\n'
    || E'  IF v_mode_216 = ''p2'' THEN\n'
    || E'    IF EXISTS (SELECT 1 FROM public.stock_adjustment_items i WHERE i.adjustment_id = v_adj.id AND i.difference_qty > 0) THEN\n'
    || E'      IF v_adj.increase_account_id IS NULL THEN RAISE EXCEPTION ''INCREASE_ACCOUNT_REQUIRED''; END IF;\n'
    || E'      SELECT sum(i.difference_qty * COALESCE(i.new_rate, i.current_rate, 0)) INTO v_inc_216\n'
    || E'      FROM public.stock_adjustment_items i WHERE i.adjustment_id = v_adj.id AND i.difference_qty > 0;\n'
    || E'      v_counters_216 := v_counters_216 || jsonb_build_object(''account_id'', v_adj.increase_account_id,\n'
    || E'        ''role'', ''adjustment_increase'', ''amount'', -round(v_inc_216, 2));\n'
    || E'    END IF;\n'
    || E'    IF EXISTS (SELECT 1 FROM public.stock_adjustment_items i WHERE i.adjustment_id = v_adj.id AND i.difference_qty < 0) THEN\n'
    || E'      IF v_adj.decrease_account_id IS NULL THEN RAISE EXCEPTION ''DECREASE_ACCOUNT_REQUIRED''; END IF;\n'
    || E'      v_counters_216 := v_counters_216 || jsonb_build_object(''account_id'', v_adj.decrease_account_id,\n'
    || E'        ''role'', ''adjustment_decrease'', ''balance'', ''outgoing'');\n'
    || E'    END IF;\n'
    || E'    v_doc_216 := wardah_internal.inventory_doc_post_p2_216(v_adj.org_id, ''stock_adjustment'', v_adj.id,\n'
    || E'      v_adj.adjustment_number, wardah_internal.org_posting_date_212(v_adj.org_id, v_adj.posting_date), v_counters_216,\n'
    || E'      ''stock-adjustment:'' || v_adj.id::text, ''Stock Adjustment'', v_adj.reason);\n'
    || E'    v_gl := jsonb_build_object(''entry_id'', v_doc_216->>''gl_entry_id'');\n'
    || E'  ELSIF v_amount > 0 THEN',
    E'    ''gl_entry_id'', NULLIF(v_gl ->> ''entry_id'', '''')::uuid\n  ) || COALESCE(v_doc_216, ''{}''::jsonb);\nEND;'
  ]);

-- 4.4 Adjustment cancel (§3.5): gate after the status checks; in p2 a pre-cutover adjustment is refused
-- (STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER: its legacy net entry is inside the openings) and the entry is the exact
-- negative of the original's counters, the inventory lines from the reversal rows.
SELECT pg_temp.m216_edit('public.rpc_cancel_stock_adjustment(uuid,text)', 'ADJUSTMENT_CANCEL',
  ARRAY[
    E'  v_lines jsonb;\nBEGIN',
    E'    RETURN jsonb_build_object(''success'', true, ''duplicate'', true, ''adjustment_id'', v_adj.id);',
    E'  IF NULLIF(trim(p_reason), '''') IS NULL THEN RAISE EXCEPTION ''CANCELLATION_REASON_REQUIRED''; END IF;\n',
    E'  IF v_adj.canonical_gl_entry_id IS NOT NULL THEN\n    SELECT jsonb_agg(',
    E'    ''reversal_gl_entry_id'', NULLIF(v_gl ->> ''entry_id'', '''')::uuid\n  );\nEND;'
  ],
  ARRAY[
    E'  v_lines jsonb;\n  v_mode_216 text;\n  v_doc_216 jsonb;\n  v_counters_216 jsonb;\nBEGIN',
    E'    RETURN jsonb_build_object(''success'', true, ''duplicate'', true, ''adjustment_id'', v_adj.id)\n'
    || E'      || wardah_internal.inventory_doc_replay_result_216(v_adj.org_id, ''stock_adjustment_cancel'', v_adj.id);',
    E'  IF NULLIF(trim(p_reason), '''') IS NULL THEN RAISE EXCEPTION ''CANCELLATION_REASON_REQUIRED''; END IF;\n'
    || E'  -- 216 (t10-b): the inventory GL gate, before the product locks; mode none keeps the old path\n'
    || E'  v_mode_216 := wardah_internal.inventory_gl_writer_begin_214(v_adj.org_id,\n'
    || E'    wardah_internal.org_local_date_212(v_adj.org_id, now()));\n'
    || E'  IF v_mode_216 = ''p2'' THEN\n'
    || E'    IF wardah_internal.inventory_doc_side_216(v_adj.org_id, ''stock_adjustment'', v_adj.id) <> ''p2'' THEN\n'
    || E'      RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER'';\n'
    || E'    END IF;\n'
    || E'    SELECT r.counters INTO v_counters_216 FROM wardah_internal.inventory_doc_postings_216 r\n'
    || E'    WHERE r.org_id = v_adj.org_id AND r.source = ''stock_adjustment'' AND r.doc_id = v_adj.id;\n'
    || E'    IF NOT FOUND THEN\n'
    || E'      RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''INVENTORY_DOC_REGISTER_MISSING: stock_adjustment '' || v_adj.id::text;\n'
    || E'    END IF;\n'
    || E'  END IF;\n',
    E'  IF v_mode_216 = ''p2'' THEN\n'
    || E'    v_doc_216 := wardah_internal.inventory_doc_post_p2_216(v_adj.org_id, ''stock_adjustment_cancel'', v_adj.id,\n'
    || E'      ''CANCEL-'' || v_adj.adjustment_number, wardah_internal.org_local_date_212(v_adj.org_id, now()),\n'
    || E'      (SELECT COALESCE(jsonb_agg(jsonb_build_object(''account_id'', c->>''account_id'', ''role'', c->>''role'',\n'
    || E'                                                    ''amount'', -(c->>''amount'')::numeric)), ''[]''::jsonb)\n'
    || E'       FROM jsonb_array_elements(v_counters_216) c),\n'
    || E'      ''stock-adjustment-reversal:'' || v_adj.id::text, ''Stock Adjustment Reversal'', ''Reversal: '' || p_reason);\n'
    || E'    v_gl := jsonb_build_object(''entry_id'', v_doc_216->>''gl_entry_id'');\n'
    || E'  ELSIF v_adj.canonical_gl_entry_id IS NOT NULL THEN\n    SELECT jsonb_agg(',
    E'    ''reversal_gl_entry_id'', NULLIF(v_gl ->> ''entry_id'', '''')::uuid\n  ) || COALESCE(v_doc_216, ''{}''::jsonb);\nEND;'
  ]);

-- 4.5 Manual movement (§3.6, b1): refused in p2 (MANUAL_STOCK_MOVEMENT_NOT_IN_P2; the adjustment document replaces it);
-- unchanged in mode none. The gate comes before the product lock.
SELECT pg_temp.m216_edit('public.rpc_manual_stock_movement_v2(jsonb)', 'MANUAL_MOVEMENT',
  ARRAY[E'  PERFORM public.wardah_assert_org_member(v_org);\n'],
  ARRAY[E'  PERFORM public.wardah_assert_org_member(v_org);\n'
     || E'  -- 216 (t10-b, b1): no counter account, no approval: refused once the organization is in p2\n'
     || E'  IF wardah_internal.inventory_gl_writer_begin_214(v_org, wardah_internal.org_local_date_212(v_org, now()), false) = ''p2'' THEN\n'
     || E'    RAISE EXCEPTION USING ERRCODE = ''55000'', MESSAGE = ''MANUAL_STOCK_MOVEMENT_NOT_IN_P2'';\n'
     || E'  END IF;\n']);

-- ---------------------------------------------------------------------------
-- 5. Correction of a pre-cutover adjustment (§3.5أ): stock_adjustments.corrects_adjustment_id, written once while the
-- correction is a DRAFT, never changed; the original must be in the same organization, SUBMITTED, a stock adjustment
-- whose rows are historical (§4.0); the organization must be in p2. Guarded by a trigger on every path; audited.
-- ---------------------------------------------------------------------------
ALTER TABLE public.stock_adjustments ADD COLUMN corrects_adjustment_id uuid REFERENCES public.stock_adjustments(id);

CREATE FUNCTION wardah_internal.stock_adjustment_correction_guard_216()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_org uuid := COALESCE(NEW.org_id, NEW.organization_id);
  v_t record;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.corrects_adjustment_id IS NOT DISTINCT FROM NEW.corrects_adjustment_id THEN
      RETURN NEW;
    END IF;
    IF OLD.corrects_adjustment_id IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STOCK_ADJUSTMENT_CORRECTION_LINK_IMMUTABLE';
    END IF;
  ELSIF NEW.corrects_adjustment_id IS NULL THEN
    RETURN NEW;
  END IF;
  SELECT a.id, COALESCE(a.org_id, a.organization_id) AS org_id, a.status INTO v_t
  FROM public.stock_adjustments a WHERE a.id = NEW.corrects_adjustment_id;
  IF NEW.status IS DISTINCT FROM 'DRAFT' OR NOT FOUND OR v_t.org_id IS DISTINCT FROM v_org OR v_t.id = NEW.id
     OR v_t.status IS DISTINCT FROM 'SUBMITTED'
     OR wardah_internal.inventory_gl_mode_214(v_org) <> 'p2'
     OR wardah_internal.inventory_doc_side_216(v_org, 'stock_adjustment', v_t.id) <> 'before_cutover' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'STOCK_ADJUSTMENT_CORRECTION_TARGET_INVALID';
  END IF;
  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (v_org, auth.uid(), 'inventory.stock_adjustment.correction_link', 'stock_adjustment', NEW.id::text,
          jsonb_build_object('corrects_adjustment_id', NEW.corrects_adjustment_id),
          jsonb_build_object('source', 'stock_adjustment_correction_guard_216', 'migration', 216));
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.stock_adjustment_correction_guard_216() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER zz_stock_adjustment_correction_216
  BEFORE INSERT OR UPDATE OF corrects_adjustment_id ON public.stock_adjustments
  FOR EACH ROW EXECUTE FUNCTION wardah_internal.stock_adjustment_correction_guard_216();
ALTER TABLE public.stock_adjustments ENABLE ALWAYS TRIGGER zz_stock_adjustment_correction_216;

-- The link RPC: the authority of the adjustment submit (organization admin), on a DRAFT correction.
CREATE FUNCTION public.rpc_link_stock_adjustment_correction_216(p_adjustment_id uuid, p_corrects_adjustment_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_org uuid;
BEGIN
  SELECT COALESCE(a.org_id, a.organization_id) INTO v_org FROM public.stock_adjustments a WHERE a.id = p_adjustment_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'ADJUSTMENT_NOT_FOUND';
  END IF;
  PERFORM public.wardah_assert_org_admin(v_org);
  PERFORM 1 FROM public.stock_adjustments a WHERE a.id = p_adjustment_id FOR UPDATE;
  UPDATE public.stock_adjustments SET corrects_adjustment_id = p_corrects_adjustment_id, updated_by = auth.uid(), updated_at = now()
  WHERE id = p_adjustment_id;
  RETURN jsonb_build_object('success', true, 'adjustment_id', p_adjustment_id, 'corrects_adjustment_id', p_corrects_adjustment_id);
END
$fn$;
REVOKE ALL ON FUNCTION public.rpc_link_stock_adjustment_correction_216(uuid, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_link_stock_adjustment_correction_216(uuid, uuid) TO authenticated;
-- ---------------------------------------------------------------------------
-- 6. Historical rows and documents (design §4.0, §4.2, §4.3أ). Read only, no grant.
-- ---------------------------------------------------------------------------
-- 6.0 The historical rows that 216 replays: inventory_gl_cutover_rows_214 without the cutover's own alignment rows
-- (voucher 'Inventory Cutover Alignment', written by the cutover itself, §4.1ب): they are the cutover, not history, so the
-- state after the cutover's writes equals the state before them (rebuild of check (a)).
CREATE FUNCTION wardah_internal.inventory_gl_history_rows_216(p_org uuid, p_has_cutover boolean, p_cutover_seq bigint)
RETURNS TABLE(id uuid, warehouse_id uuid, product_id uuid, svd numeric, issue boolean, acc uuid)
LANGUAGE sql
STABLE
SET search_path TO ''
AS $fn$
  SELECT c.id, c.warehouse_id, c.product_id, c.svd, c.issue, c.acc
  FROM wardah_internal.inventory_gl_cutover_rows_214(p_org, p_has_cutover, p_cutover_seq) c
  WHERE NOT EXISTS (SELECT 1 FROM public.stock_ledger_entries s
                    WHERE s.id = c.id AND s.voucher_type = 'Inventory Cutover Alignment')
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_history_rows_216(uuid, boolean, bigint) FROM PUBLIC, anon, authenticated, service_role;

-- 6.1 One walk of every historical SLE row of the organization, per bin, in the order of inventory_gl_bin_replay_214,
-- with its in-force account (inventory_gl_cutover_rows_214). It is the only replay of the bin arithmetic in 216: the
-- document replay (6.2), the manual movements and the bin drift check (7) all read it, so no report accepts a row that
-- another refuses (owner condition of 2026-12-09 on card D1).
-- For an outgoing row of a Weighted Average product, matched says which writer arithmetic reproduces the row:
--   'pre_214': rate = value / qty, cogs = qty x rate, svd = round4(-cogs), bin = round4(GREATEST(value - cogs, 0))
--              (the arithmetic of inventory_gl_bin_replay_214, unchanged);
--   '214':     svd = -round4(qty x value / qty) (the whole value when the bin empties), bin = value + svd (the 214 helper);
--   'either':  both reproduce the row and leave the same bin value (nothing tells them apart, nothing depends on it);
--   NULL:      neither (or FIFO/LIFO, OPEN-t-1).
-- When both formulas give the recorded svd but leave different bin values (a cost exactly at half of the fourth decimal),
-- the row's recorded stock_value (the bin after the row, written by the same writer) names the writer; no tolerance is
-- widened: each row must equal one formula exactly. cogs_pre (round6 of the pre-214 cost) and cogs_214 (-svd) are the
-- costs each writer returned to its document; replay_after is the replayed bin value after the row.
-- 'reversal' marks a Stock Adjustment Reversal that restores the state before its adjustment (214 rule); 'incoming' an
-- incoming row.
CREATE FUNCTION wardah_internal.inventory_gl_walk_216(p_org uuid, p_has_cutover boolean, p_cutover_seq bigint)
RETURNS TABLE(id uuid, warehouse_id uuid, product_id uuid, voucher_type text, voucher_id uuid, entry_seq bigint,
              walk_no bigint, qty numeric, svd numeric, recorded_value numeric, acc uuid, matched text,
              cogs_pre numeric, cogs_214 numeric, replay_after numeric, exp_pre numeric, exp_214 numeric)
LANGUAGE plpgsql
STABLE
SET search_path TO ''
AS $fn$
DECLARE
  v_r record;
  v_wh uuid;
  v_prod uuid;
  v_wa boolean;
  v_q numeric;
  v_v numeric;
  v_rate numeric;
  v_cogs numeric;
  v_pre numeric;
  v_new numeric;
  v_after_pre numeric;
  v_after_new numeric;
  v_ok_pre boolean;
  v_ok_new boolean;
  v_before jsonb;
  v_n bigint := 0;
BEGIN
  FOR v_r IN
    SELECT s.id, s.warehouse_id, s.product_id, s.voucher_type::text AS voucher_type, s.voucher_id, s.entry_seq,
           COALESCE(s.actual_qty, 0) AS qty, COALESCE(s.stock_value_difference, 0) AS svd, s.stock_value AS sv, c.acc
    FROM public.stock_ledger_entries s
    JOIN wardah_internal.inventory_gl_history_rows_216(p_org, p_has_cutover, p_cutover_seq) c ON c.id = s.id
    ORDER BY s.warehouse_id, s.product_id, s.entry_seq IS NOT NULL, s.entry_seq, s.posting_datetime, s.id
  LOOP
    IF v_wh IS DISTINCT FROM v_r.warehouse_id OR v_prod IS DISTINCT FROM v_r.product_id THEN
      v_wh := v_r.warehouse_id;
      v_prod := v_r.product_id;
      v_q := 0;
      v_v := 0;
      v_before := '{}'::jsonb;
      v_wa := COALESCE((SELECT p.valuation_method::text FROM public.products p WHERE p.id = v_prod), 'Weighted Average')
              = 'Weighted Average';
    END IF;
    v_n := v_n + 1;
    id := v_r.id; warehouse_id := v_r.warehouse_id; product_id := v_r.product_id; voucher_type := v_r.voucher_type;
    voucher_id := v_r.voucher_id; entry_seq := v_r.entry_seq; walk_no := v_n; qty := v_r.qty; svd := v_r.svd;
    recorded_value := v_r.sv; acc := v_r.acc; matched := NULL; cogs_pre := NULL; cogs_214 := NULL;
    exp_pre := NULL; exp_214 := NULL;
    IF v_r.voucher_id IS NOT NULL AND v_r.voucher_type = 'Stock Adjustment' AND NOT v_before ? v_r.voucher_id::text THEN
      v_before := v_before || jsonb_build_object(v_r.voucher_id::text, jsonb_build_array(v_q, v_v));
    END IF;
    IF v_r.voucher_type = 'Stock Adjustment Reversal' THEN
      IF v_r.voucher_id IS NOT NULL AND v_before ? v_r.voucher_id::text
         AND EXISTS (SELECT 1 FROM public.stock_ledger_entries o
                     WHERE o.org_id = p_org AND o.warehouse_id = v_wh AND o.product_id = v_prod
                       AND o.voucher_type = 'Stock Adjustment' AND o.voucher_id = v_r.voucher_id AND o.is_cancelled IS TRUE
                       AND COALESCE(o.actual_qty, 0) = -v_r.qty AND COALESCE(o.stock_value_difference, 0) = -v_r.svd) THEN
        matched := 'reversal';
        v_q := (v_before -> v_r.voucher_id::text ->> 0)::numeric;
        v_v := (v_before -> v_r.voucher_id::text ->> 1)::numeric;
      ELSE
        v_v := round(v_v + v_r.svd, 4);
        v_q := v_q + v_r.qty;
      END IF;
    ELSIF v_r.qty < 0 THEN
      v_rate := CASE WHEN v_q > 0 THEN v_v / v_q ELSE 0 END;
      v_cogs := (-v_r.qty) * v_rate;
      v_pre := round(-v_cogs, 4);
      v_after_pre := round(GREATEST(v_v - v_cogs, 0), 4);
      v_new := CASE WHEN v_q > 0 AND v_q + v_r.qty = 0 THEN -v_v
                    WHEN v_q > 0 THEN -round((-v_r.qty) * v_v / v_q, 4) END;
      v_after_new := v_v + v_new;
      v_ok_pre := v_wa AND v_r.svd = v_pre;
      v_ok_new := v_wa AND v_new IS NOT NULL AND v_r.svd = v_new;
      IF v_ok_pre AND v_ok_new AND v_after_pre <> v_after_new THEN
        -- the svd fits both: the bin value the writer left names it
        v_ok_pre := v_r.sv IS NOT DISTINCT FROM v_after_pre;
        v_ok_new := v_r.sv IS NOT DISTINCT FROM v_after_new;
      END IF;
      cogs_pre := round(v_cogs, 6);
      cogs_214 := -v_r.svd;
      exp_pre := v_pre;
      exp_214 := v_new;
      IF v_ok_pre AND v_ok_new THEN
        matched := 'either';
        v_v := v_after_pre;
      ELSIF v_ok_pre THEN
        matched := 'pre_214';
        v_v := v_after_pre;
      ELSIF v_ok_new THEN
        matched := '214';
        v_v := v_after_new;
      ELSE
        v_v := v_after_pre;
      END IF;
      v_q := v_q + v_r.qty;
    ELSE
      matched := 'incoming';
      v_v := round(v_v + v_r.svd, 4);
      v_q := v_q + v_r.qty;
    END IF;
    replay_after := v_v;
    RETURN NEXT;
  END LOOP;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_walk_216(uuid, boolean, bigint) FROM PUBLIC, anon, authenticated, service_role;

-- 6.1a The writer of each row. 214 replaced the helper at one moment for the whole database, and entry_seq (212) is one
-- server sequence: every row written by the pre-214 helper precedes every row written by the 214 helper. So:
--   a 'pre_214' row after a '214' row (by entry_seq), or a '214' row with no entry_seq (written before 212) or before a
--   'pre_214' row, is an order conflict: writer NULL (not reproduced; its bin and document are not explained, owner
--   classification needed), listed in the report as replay_order_conflicts;
--   an 'either' row before the last 'pre_214' row (or with no entry_seq) is 'pre_214', after the first '214' row is
--   '214', and stays 'either' between them (no evidence either way; both arithmetics give the same svd and bin value).
-- writer is what every 216 check reads; matched keeps the raw walk result for the report.
CREATE FUNCTION wardah_internal.inventory_gl_rows_216(p_org uuid, p_has_cutover boolean, p_cutover_seq bigint)
RETURNS TABLE(id uuid, warehouse_id uuid, product_id uuid, voucher_type text, voucher_id uuid, entry_seq bigint,
              walk_no bigint, qty numeric, svd numeric, recorded_value numeric, acc uuid, matched text, writer text,
              order_conflict boolean, cogs_pre numeric, cogs_214 numeric, replay_after numeric,
              exp_pre numeric, exp_214 numeric)
LANGUAGE sql
STABLE
SET search_path TO ''
AS $fn$
WITH w AS MATERIALIZED (
  SELECT * FROM wardah_internal.inventory_gl_walk_216(p_org, p_has_cutover, p_cutover_seq)
), b AS (
  SELECT max(w.entry_seq) FILTER (WHERE w.matched = 'pre_214') AS last_pre,
         min(w.entry_seq) FILTER (WHERE w.matched = '214') AS first_214
  FROM w
), x AS (
  SELECT w.*,
         CASE w.matched
           WHEN 'pre_214' THEN w.entry_seq IS NOT NULL AND w.entry_seq > b.first_214
           WHEN '214' THEN w.entry_seq IS NULL OR w.entry_seq < b.last_pre
           ELSE false END AS conflict,
         b.last_pre, b.first_214
  FROM w CROSS JOIN b
)
SELECT x.id, x.warehouse_id, x.product_id, x.voucher_type, x.voucher_id, x.entry_seq, x.walk_no, x.qty, x.svd,
       x.recorded_value, x.acc, x.matched,
       CASE WHEN x.conflict THEN NULL
            WHEN x.matched = 'either' AND (x.entry_seq IS NULL OR x.entry_seq < x.last_pre) THEN 'pre_214'
            WHEN x.matched = 'either' AND x.entry_seq > x.first_214 THEN '214'
            ELSE x.matched END,
       x.conflict, x.cogs_pre, x.cogs_214, x.replay_after, x.exp_pre, x.exp_214
FROM x
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_rows_216(uuid, boolean, bigint) FROM PUBLIC, anon, authenticated, service_role;

-- 6.2 The historical documents with their posted entry and the replay of the old writer (design §4.2, signed: debit +,
-- credit -). posted = the posted line(s) of the document's own entry on its inventory-side account (posted_account);
-- replay = the old writer's formula from the exact document value; item = posted - sum svd. Explained
-- ('historical_rounding') only when every row is reproduced and posted = replay exactly. Owner review of
-- 2026-12-09 20:04Z:
--   P1-1 a delivery whose outgoing rows both writers reproduce ('either', no other row of the organization naming the
--        writer by order) is replayed automatically only when both writers give the same entry amount; otherwise it is
--        'writer_ambiguous' (blocking) unless p_writers names its writer (an attestation with independent evidence).
--        The posted amount never chooses the formula that proves it;
--   P1-3 the rows of a document may sit on several in-force accounts (an adjustment with lines in two warehouses): the
--        replayed total is split per account (parts: each account's share round2 of its rows, the last account by id
--        takes the rest), each share reclassified to its account in the cutover entry;
--   P2-1 a receipt line of a purchase order is replayed at goods_receipt_lines.unit_cost, the price the writer copied
--        from the order line at receipt (both numeric(.,4): the writer's own precision), never the live order price;
--        a line without an order keeps H7 (round6(unit_cost_entered / factor)). diagnosis names an order line whose
--        price changed after the receipt.
CREATE FUNCTION wardah_internal.inventory_gl_document_replay_216(p_org uuid, p_has_cutover boolean, p_cutover_seq bigint,
                                                                p_writers jsonb DEFAULT '[]'::jsonb)
RETURNS TABLE(source text, doc_id uuid, sle_ids uuid[], svd_sum numeric, row_account uuid, posted_account uuid,
              posted numeric, replay numeric, entry_id uuid, entry_status text, outgoing_order text, status text, item numeric,
              candidates jsonb, attested_writer text, parts jsonb, diagnosis jsonb)
LANGUAGE sql
STABLE
SET search_path TO ''
AS $fn$
WITH r AS MATERIALIZED (
  SELECT * FROM wardah_internal.inventory_gl_rows_216(p_org, p_has_cutover, p_cutover_seq)
), rd AS (
  SELECT r.*, CASE r.voucher_type WHEN 'Goods Receipt' THEN 'goods_receipt' WHEN 'Delivery Note' THEN 'delivery_note'
                                  WHEN 'Stock Adjustment' THEN 'stock_adjustment' ELSE 'stock_adjustment_cancel' END AS source
  FROM r
  WHERE r.voucher_type IN ('Goods Receipt', 'Delivery Note', 'Stock Adjustment', 'Stock Adjustment Reversal')
    AND r.voucher_id IS NOT NULL
), d AS (
  SELECT rd.source, rd.voucher_id AS doc_id, array_agg(rd.id ORDER BY rd.id) AS sle_ids, sum(rd.svd) AS s,
         count(DISTINCT rd.acc) AS nacc, min(rd.acc::text)::uuid AS acc,
         bool_and(rd.writer IS NOT NULL) AS rows_ok,
         -- a row whose writer is NULL (not reproduced) makes the document not replayable (COALESCE: bool_and skips NULLs)
         bool_and(rd.qty >= 0 OR COALESCE(rd.writer IN ('pre_214', '214', 'either'), false)) AS out_ok,
         bool_and(COALESCE(rd.writer = 'reversal', false)) AS rev_ok,
         sum(rd.cogs_pre) FILTER (WHERE rd.qty < 0) AS cogs_pre,
         sum(rd.cogs_214) FILTER (WHERE rd.qty < 0) AS cogs_214,
         -- one document is written by one writer in one transaction: its outgoing rows share one arithmetic
         CASE WHEN bool_or(rd.qty < 0 AND rd.writer = 'pre_214') AND bool_or(rd.qty < 0 AND rd.writer = '214') THEN 'mixed'
              WHEN bool_or(rd.qty < 0 AND rd.writer = 'pre_214') THEN 'pre_214'
              WHEN bool_or(rd.qty < 0 AND rd.writer = '214') THEN '214'
              WHEN bool_or(rd.qty < 0) THEN 'either' END AS orders,
         COALESCE(jsonb_agg(jsonb_build_object('sle_id', rd.id, 'qty', rd.qty, 'recorded', rd.svd, 'matched', rd.matched,
                                               'order_conflict', rd.order_conflict, 'expected_pre_214', rd.exp_pre,
                                               'expected_214', rd.exp_214) ORDER BY rd.walk_no)
                  FILTER (WHERE rd.writer IS NULL), '[]'::jsonb) AS rows_not_reproduced
  FROM rd
  GROUP BY 1, 2
), da AS (
  SELECT rd.source, rd.voucher_id AS doc_id, rd.acc, sum(rd.svd) AS s
  FROM rd GROUP BY 1, 2, 3
), gl AS MATERIALIZED (
  -- the receipt lines as the writer valued them (P2-1)
  SELECT l.goods_receipt_id AS doc_id, l.id AS line_id, l.product_id, l.received_quantity AS q,
         CASE WHEN l.purchase_order_line_id IS NOT NULL THEN l.unit_cost
              ELSE round(l.unit_cost_entered / l.conversion_factor_snapshot, 6) END AS cost,
         l.purchase_order_line_id IS NOT NULL AND pol.unit_price IS DISTINCT FROM l.unit_cost AS price_changed
  FROM public.goods_receipt_lines l
  LEFT JOIN public.purchase_order_lines pol ON pol.id = l.purchase_order_line_id
  WHERE l.org_id = p_org AND l.quality_status = 'accepted' AND l.received_quantity > 0
    AND l.goods_receipt_id IN (SELECT d.doc_id FROM d WHERE d.source = 'goods_receipt')
), w AS (
  SELECT x->>'source' AS source, (x->>'doc_id')::uuid AS doc_id, x->>'writer' AS writer
  FROM jsonb_array_elements(COALESCE(p_writers, '[]'::jsonb)) x
  WHERE jsonb_typeof(x) = 'object' AND pg_input_is_valid(COALESCE(x->>'doc_id', ''), 'uuid')
), e AS (
  SELECT d.*, x.entry_id, g.status::text AS entry_status, w.writer AS attested,
         CASE d.source
           WHEN 'goods_receipt' THEN (SELECT l.account_id FROM public.gl_entry_lines l WHERE l.entry_id = x.entry_id AND l.line_number = 1)
           WHEN 'delivery_note' THEN (SELECT l.account_id FROM public.gl_entry_lines l WHERE l.entry_id = x.entry_id AND l.line_number = 2)
           ELSE (SELECT a.inventory_account_id FROM public.stock_adjustments a WHERE a.id = d.doc_id) END AS x_acc
  FROM d
  CROSS JOIN LATERAL (SELECT CASE d.source
      WHEN 'goods_receipt' THEN (SELECT g1.id FROM public.gl_entries g1 WHERE g1.org_id = p_org AND g1.idempotency_key = 'GR_RECEIPT:' || d.doc_id::text)
      WHEN 'delivery_note' THEN (SELECT g1.id FROM public.gl_entries g1 WHERE g1.org_id = p_org AND g1.idempotency_key = 'COGS_DELIVERY:' || d.doc_id::text)
      WHEN 'stock_adjustment' THEN (SELECT a.canonical_gl_entry_id FROM public.stock_adjustments a WHERE a.id = d.doc_id)
      ELSE (SELECT a.canonical_reversal_gl_entry_id FROM public.stock_adjustments a WHERE a.id = d.doc_id) END AS entry_id) x
  LEFT JOIN public.gl_entries g ON g.id = x.entry_id
  LEFT JOIN w ON w.source = d.source AND w.doc_id = d.doc_id
), p AS (
  SELECT e.*,
         CASE WHEN e.entry_status = 'posted'
              THEN COALESCE((SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l
                             WHERE l.entry_id = e.entry_id AND l.account_id = e.x_acc), 0)
              ELSE 0 END AS posted,
         CASE WHEN e.source = 'delivery_note' AND e.out_ok AND e.cogs_pre IS NOT NULL
              THEN jsonb_build_object('pre_214', -round(e.cogs_pre, 2), '214', -round(e.cogs_214, 2)) END AS candidates,
         CASE e.source
           WHEN 'goods_receipt' THEN
             CASE WHEN NOT EXISTS (
                    (SELECT s.product_id, s.actual_qty, s.stock_value_difference FROM public.stock_ledger_entries s
                     WHERE s.id = ANY (e.sle_ids)
                     EXCEPT ALL
                     SELECT gl.product_id, gl.q, round(gl.q * gl.cost, 4) FROM gl WHERE gl.doc_id = e.doc_id)
                    UNION ALL
                    (SELECT gl.product_id, gl.q, round(gl.q * gl.cost, 4) FROM gl WHERE gl.doc_id = e.doc_id
                     EXCEPT ALL
                     SELECT s.product_id, s.actual_qty, s.stock_value_difference FROM public.stock_ledger_entries s
                     WHERE s.id = ANY (e.sle_ids)))
                  THEN (SELECT round(sum(gl.q * gl.cost), 2) FROM gl WHERE gl.doc_id = e.doc_id) END
           WHEN 'delivery_note' THEN CASE WHEN NOT e.out_ok OR e.cogs_pre IS NULL THEN NULL
                                          WHEN e.orders = 'pre_214' THEN -round(e.cogs_pre, 2)
                                          WHEN e.orders = '214' THEN -round(e.cogs_214, 2)
                                          -- 'either': automatic only when both writers give the same amount (P1-1)
                                          WHEN e.orders = 'either' AND round(e.cogs_pre, 2) = round(e.cogs_214, 2) THEN -round(e.cogs_pre, 2)
                                          WHEN e.orders = 'either' AND e.attested = 'pre_214' THEN -round(e.cogs_pre, 2)
                                          WHEN e.orders = 'either' AND e.attested = '214' THEN -round(e.cogs_214, 2) END
           WHEN 'stock_adjustment' THEN CASE WHEN e.out_ok AND e.orders IS DISTINCT FROM 'mixed' THEN sign(e.s) * round(abs(e.s), 2) END
           ELSE CASE WHEN e.rev_ok THEN
             -(SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.stock_adjustments a
               JOIN public.gl_entries g2 ON g2.id = a.canonical_gl_entry_id AND g2.status = 'posted'
               JOIN public.gl_entry_lines l ON l.entry_id = g2.id AND l.account_id = a.inventory_account_id
               WHERE a.id = e.doc_id) END
         END AS replay
  FROM e
), q AS (
  SELECT p.*,
         CASE WHEN p.entry_status IS NOT NULL AND p.entry_status <> 'posted' THEN 'entry_not_posted'
              WHEN NOT p.rows_ok THEN 'not_replayable'
              WHEN p.replay IS NULL AND p.source = 'delivery_note' AND p.orders = 'either' AND p.candidates IS NOT NULL
                THEN 'writer_ambiguous'
              WHEN p.replay IS NULL THEN 'not_replayable'
              WHEN p.posted <> p.replay THEN 'unexplained'
              ELSE 'historical_rounding' END AS st
  FROM p
)
SELECT q.source, q.doc_id, q.sle_ids, q.s, CASE WHEN q.nacc = 1 THEN q.acc END, q.x_acc, q.posted, q.replay, q.entry_id,
       q.entry_status, q.orders, q.st, q.posted - q.s, q.candidates, q.attested,
       -- the posted amount per row account: round2 of the account's rows, the last account (by id) takes the rest
       CASE WHEN q.st = 'historical_rounding' THEN
         (SELECT jsonb_agg(jsonb_build_object('account_id', y.acc, 'svd_sum', y.s,
                   'share', CASE WHEN y.rn = y.n THEN q.posted - COALESCE(y.before, 0) ELSE y.r2 END) ORDER BY y.acc::text)
          FROM (SELECT da.acc, da.s, sign(da.s) * round(abs(da.s), 2) AS r2,
                       row_number() OVER (ORDER BY da.acc::text) AS rn, count(*) OVER () AS n,
                       sum(sign(da.s) * round(abs(da.s), 2)) OVER (ORDER BY da.acc::text ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS before
                FROM da WHERE da.source = q.source AND da.doc_id = q.doc_id) y) END,
       jsonb_strip_nulls(jsonb_build_object(
         'entry', CASE WHEN q.entry_id IS NULL THEN 'missing' WHEN q.entry_status <> 'posted' THEN q.entry_status END,
         'rows_not_reproduced', NULLIF(q.rows_not_reproduced, '[]'::jsonb),
         'receipt_lines_not_matching_rows', CASE WHEN q.source = 'goods_receipt' AND q.replay IS NULL THEN true END,
         'order_price_changed_after_receipt',
           (SELECT NULLIF(jsonb_agg(gl.line_id ORDER BY gl.line_id), '[]'::jsonb) FROM gl WHERE gl.doc_id = q.doc_id AND gl.price_changed),
         'writer_candidates', CASE WHEN q.st = 'writer_ambiguous' THEN q.candidates END,
         'posted_vs_replay', CASE WHEN q.st = 'unexplained' THEN jsonb_build_object('posted', q.posted, 'replay', q.replay) END))
FROM q
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_document_replay_216(uuid, boolean, bigint, jsonb) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 7. The cutover state: one computation for the report (before and after 216's execution) and for the execution
-- (design §4.1-4.3أ; paper t8). Read only, no grant. Classifications are inputs; the report passes none.
--   per union account A: cutover_line L_A = opening - ledger = bin_rounding + bin_drift + remap_transfer +
--     unposted_issues (214 items) + historical_documents + document_reclass + manual_movements (216 items) + unexplained
--   WIP: L_W = opening - ledger = opening_rounding + issues (sum of cost_material) + legacy_issue_entries + unexplained
--   every unexplained amount is zero or classified at the halala (t8-b); the rounding line R = -(sum of the lines) is
--   then the sum of the components (each one's contribution to R), by construction and checked.
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.inventory_cutover_state_216(p_org uuid, p_cutover_date date, p_classifications jsonb,
                                                           p_drift_classifications jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_mode text := wardah_internal.inventory_gl_mode_214(p_org);
  v_cut wardah_internal.inventory_gl_cutover_214;
  v_has boolean;
  v_date date := COALESCE(p_cutover_date, wardah_internal.org_local_date_212(p_org, now()));
  v_wip_acc uuid := wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE');
  v_round_acc uuid := wardah_internal.inventory_gl_event_account_214(p_org, 'ROUNDING_DIFFERENCE');
  v_cls jsonb := COALESCE(p_classifications, '[]'::jsonb);
  v_dcls jsonb := COALESCE(p_drift_classifications, '[]'::jsonb);
  v_blocking text[] := '{}';
  v_errors text[] := '{}';
  v_period record;
  v_writers jsonb;
  v_journal record;
  v_late jsonb;
  v_unreplayed jsonb;
  v_openings jsonb := '[]'::jsonb;
  v_named uuid[] := '{}';
  v_attested jsonb;
  v_sources jsonb;
  v_no_account jsonb;
  v_union uuid[];
  v_docs jsonb;
  v_manual jsonb;
  v_issues jsonb;
  v_bins jsonb;
  v_conflicts jsonb;
  v_accounts jsonb;
  v_wip jsonb;
  v_wip_keys jsonb;
  v_missing jsonb;
  v_drafts jsonb;
  v_lines jsonb := '[]'::jsonb;
  v_components jsonb := '[]'::jsonb;
  v_round numeric;
  v_c jsonb;
BEGIN
  SELECT * INTO v_cut FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = p_org;
  v_has := v_cut.org_id IS NOT NULL;
  IF v_mode = 'p2' THEN
    v_blocking := v_blocking || 'CUTOVER_ALREADY_EXECUTED'::text;
  END IF;

  SELECT COALESCE(jsonb_agg(w), '[]'::jsonb) INTO v_writers FROM wardah_internal.inventory_gl_unconverted_writers_214() w;
  IF jsonb_array_length(v_writers) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_WRITERS_NOT_CONVERTED'::text;
  END IF;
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

  SELECT COALESCE(jsonb_agg(jsonb_build_object('warehouse_id', w.id, 'code', w.code,
           'inventory_account_id', w.inventory_account_id, 'stock_account', m.stock_account) ORDER BY w.code, w.id), '[]'::jsonb)
  INTO v_sources
  FROM public.warehouses w LEFT JOIN public.warehouse_gl_mapping m ON m.warehouse_id = w.id
  WHERE w.org_id = p_org AND w.inventory_account_id IS DISTINCT FROM m.stock_account
    AND (w.inventory_account_id IS NOT NULL OR m.stock_account IS NOT NULL);
  IF jsonb_array_length(v_sources) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_WAREHOUSE_ACCOUNT_SOURCES_DIVERGE'::text;
  END IF;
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
  SELECT COALESCE(array_agg(u ORDER BY u), '{}'::uuid[]) INTO v_union FROM wardah_internal.inventory_gl_union_accounts_214(p_org) u;

  -- owner decision of 2026-12-09 20:04Z: the cutover entry is numbered by a valid active journal, the one
  -- rpc_create_journal_entry takes (the oldest active journal of the organization) and the execution names: active with
  -- a sequence prefix (generate_entry_number). Without one the numbering falls back to MAX+1 and collides under
  -- concurrency (finding of the implementation, sessions S4a).
  SELECT j.id, j.code, j.sequence_prefix INTO v_journal FROM public.journals j
  WHERE j.org_id = p_org AND j.is_active IS TRUE ORDER BY j.created_at, j.id LIMIT 1;
  IF v_journal.id IS NULL OR NULLIF(btrim(COALESCE(v_journal.sequence_prefix, '')), '') IS NULL THEN
    v_blocking := v_blocking || 'CUTOVER_JOURNAL_NOT_READY'::text;
  END IF;

  -- P1-2 (owner review of 2026-12-09 20:04Z): the opening is dated the cutover date, so every historical movement and
  -- every posted entry on a control account must be dated before it. A movement or an entry dated on or after the
  -- cutover date (history written in the cutover period before the execution, or an old writer's entry dated its
  -- writing day) would be carried into an opening dated earlier than itself: refused, listed, never loaded.
  SELECT jsonb_build_object(
           'rows', COALESCE((SELECT jsonb_agg(jsonb_build_object('sle_id', s.id, 'voucher_type', s.voucher_type, 'voucher_id', s.voucher_id,
                                                                 'posting_date', s.posting_date) ORDER BY s.posting_date, s.id)
                             FROM public.stock_ledger_entries s
                             JOIN wardah_internal.inventory_gl_history_rows_216(p_org, v_has, v_cut.cutover_seq) h ON h.id = s.id
                             WHERE s.posting_date >= v_date), '[]'::jsonb),
           'entries', COALESCE((SELECT jsonb_agg(jsonb_build_object('entry_id', g.id, 'entry_number', g.entry_number,
                                                                    'entry_date', g.entry_date, 'idempotency_key', g.idempotency_key)
                                                 ORDER BY g.entry_date, g.id)
                                FROM public.gl_entries g
                                WHERE g.org_id = p_org AND g.status = 'posted' AND g.entry_date >= v_date
                                  AND NOT EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214 c WHERE c.entry_id = g.id)
                                  AND EXISTS (SELECT 1 FROM public.gl_entry_lines l WHERE l.entry_id = g.id
                                              AND (l.account_id = ANY (v_union) OR l.account_id = v_wip_acc))), '[]'::jsonb))
  INTO v_late;
  IF NOT v_has AND (jsonb_array_length(v_late->'rows') > 0 OR jsonb_array_length(v_late->'entries') > 0) THEN
    v_blocking := v_blocking || 'CUTOVER_HISTORY_AFTER_CUTOVER_DATE'::text;
  END IF;

  -- P1-3: every historical row of a Weighted Average product that no writer arithmetic reproduces (or whose writer
  -- contradicts the order of the eras) is unproven: blocking whatever its amount, unless its bin's drift carries an
  -- explicit drift classification (that bin, its rows listed). FIFO/LIFO rows are never reproduced (OPEN-t-1): they
  -- block as well. The diagnosis names each row with what each writer would have recorded.
  SELECT COALESCE(jsonb_agg(jsonb_build_object('sle_id', r.id, 'voucher_type', r.voucher_type, 'voucher_id', r.voucher_id,
           'entry_seq', r.entry_seq, 'qty', r.qty, 'recorded_svd', r.svd, 'expected_pre_214', r.exp_pre,
           'expected_214', r.exp_214, 'order_conflict', r.order_conflict,
           'valuation_method', (SELECT p.valuation_method::text FROM public.products p WHERE p.id = r.product_id)) ORDER BY r.walk_no),
         '[]'::jsonb)
  INTO v_unreplayed
  FROM wardah_internal.inventory_gl_rows_216(p_org, v_has, v_cut.cutover_seq) r
  WHERE r.writer IS NULL
    AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_dcls) x JOIN public.bins b ON b.id::text = x->>'bin_id'
                    WHERE b.org_id = p_org AND b.warehouse_id = r.warehouse_id AND b.product_id = r.product_id);
  IF jsonb_array_length(v_unreplayed) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_ROWS_NOT_REPLAYED'::text;
  END IF;

  -- §4.2: historical documents, replayed
  SELECT COALESCE(jsonb_agg(x.value), '[]'::jsonb) INTO v_attested
  FROM jsonb_array_elements(v_cls) x WHERE jsonb_typeof(x.value) = 'object' AND x.value->>'kind' = 'document_writer';
  SELECT COALESCE(jsonb_agg(to_jsonb(d) ORDER BY d.source, d.doc_id), '[]'::jsonb) INTO v_docs
  FROM wardah_internal.inventory_gl_document_replay_216(p_org, v_has, v_cut.cutover_seq, v_attested) d;
  -- P1-1/P1-3: a document is explained by its own replay or it blocks, whatever the amount; an account residual never
  -- covers it (no aggregate classification of an unproven document)
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_docs) d WHERE d->>'status' = 'writer_ambiguous') THEN
    v_blocking := v_blocking || 'CUTOVER_DOCUMENT_WRITER_AMBIGUOUS'::text;
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_docs) d
             WHERE d->>'status' IN ('not_replayable', 'unexplained', 'entry_not_posted')) THEN
    v_blocking := v_blocking || 'CUTOVER_DOCUMENT_UNEXPLAINED'::text;
  END IF;
  FOR v_c IN SELECT x FROM jsonb_array_elements(v_attested) x LOOP
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_docs) d
                   WHERE d->>'source' = v_c->>'source' AND d->>'doc_id' = v_c->>'doc_id' AND d->>'outgoing_order' = 'either'
                     AND d->'candidates' IS NOT NULL AND d->'candidates' <> 'null'::jsonb
                     AND d->'candidates'->'pre_214' <> d->'candidates'->'214')
       OR COALESCE(v_c->>'writer', '') NOT IN ('pre_214', '214')
       OR NULLIF(btrim(COALESCE(v_c->>'evidence', '')), '') IS NULL OR NULLIF(btrim(COALESCE(v_c->>'reason', '')), '') IS NULL THEN
      v_errors := v_errors || 'CUTOVER_DOCUMENT_WRITER_INVALID'::text;
    END IF;
  END LOOP;

  -- §4.3أ: historical manual movements per in-force account; every row must be reproduced by the bin replay.
  -- Implementation finding (2026-12-09): a historical row with no replayed source at all (a voucher type that no 216
  -- check replays: neither one of the four documents with its voucher_id, nor a material issue or return, e.g. an
  -- 'Opening Stock' row written by an older path) is in the same position as a manual movement: no entry can be found
  -- for it, and its sub-halala part could never be classified (classifications are at the halala). Such rows join the
  -- manual group of their account under the same rule (exact SLE ids, amount round2, remainder sourced to the rows).
  -- Owner decision of 2026-12-09 20:04Z: rows of this kind whose value an earlier posted entry already carried to their
  -- control account (an opening stock posted by a manual journal) are explained by that entry, named in an
  -- 'opening_entry' attestation {kind, control_account_id, entry_id, sle_ids, amount, reason}: an entry of this
  -- organization, posted, dated before the cutover, neither a system entry nor a document's own entry, whose net on the
  -- control account = amount = round2 of the named rows (2dp, no tolerance), used once (distinct entries, disjoint
  -- rows). Its rows leave the manual group; the rest (entry - rows, below the halala) is an 'opening_entry_remainder'
  -- component sourced to the rows. No line on another account: no offsetting lines.
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', r.id, 'acc', r.acc, 'svd', r.svd, 'ok', r.writer IS NOT NULL,
                                               'voucher_type', r.voucher_type)), '[]'::jsonb)
  INTO v_c
  FROM wardah_internal.inventory_gl_rows_216(p_org, v_has, v_cut.cutover_seq) r
  WHERE r.voucher_type IS NULL
     OR r.voucher_type NOT IN ('Goods Receipt', 'Delivery Note', 'Stock Adjustment', 'Stock Adjustment Reversal',
                               'Material Consumption', 'Material Return')
     OR (r.voucher_id IS NULL AND r.voucher_type IN ('Goods Receipt', 'Delivery Note', 'Stock Adjustment',
                                                     'Stock Adjustment Reversal'));
  SELECT COALESCE(jsonb_agg(x.value || jsonb_build_object(
           'svd_sum', o.s, 'rows_found', o.n,
           'entry_net', (SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l
                         WHERE l.entry_id::text = x.value->>'entry_id' AND l.account_id::text = x.value->>'control_account_id'),
           'status', CASE
             WHEN NOT pg_input_is_valid(COALESCE(x.value->>'entry_id', ''), 'uuid')
                  OR NOT pg_input_is_valid(COALESCE(x.value->>'control_account_id', ''), 'uuid')
                  OR NOT pg_input_is_valid(COALESCE(x.value->>'amount', ''), 'numeric')
                  OR jsonb_typeof(x.value->'sle_ids') IS DISTINCT FROM 'array'
                  OR NULLIF(btrim(COALESCE(x.value->>'reason', '')), '') IS NULL
               THEN 'CUTOVER_OPENING_ENTRY_INVALID'
             WHEN NOT EXISTS (SELECT 1 FROM public.gl_entries g
                              WHERE g.id = (x.value->>'entry_id')::uuid AND g.org_id = p_org AND g.status = 'posted'
                                AND g.entry_date < v_date)
                  OR EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_system_entries_214 se WHERE se.entry_id = (x.value->>'entry_id')::uuid)
                  OR EXISTS (SELECT 1 FROM public.gl_entries g WHERE g.id = (x.value->>'entry_id')::uuid
                             AND (g.idempotency_key LIKE 'GR\_RECEIPT:%' OR g.idempotency_key LIKE 'COGS\_DELIVERY:%'
                                  OR g.idempotency_key LIKE 'MATERIAL\_ISSUE:%' OR g.idempotency_key LIKE 'INVENTORY\_CUTOVER:%'))
                  OR EXISTS (SELECT 1 FROM public.stock_adjustments a
                             WHERE a.canonical_gl_entry_id = (x.value->>'entry_id')::uuid
                                OR a.canonical_reversal_gl_entry_id = (x.value->>'entry_id')::uuid)
                  OR EXISTS (SELECT 1 FROM wardah_internal.inventory_doc_postings_216 dp WHERE dp.entry_id = (x.value->>'entry_id')::uuid)
               THEN 'CUTOVER_OPENING_ENTRY_INVALID'
             WHEN (SELECT count(*) FROM jsonb_array_elements(v_cls) y
                   WHERE y.value->>'kind' = 'opening_entry' AND y.value->>'entry_id' = x.value->>'entry_id') > 1
                  -- used by an earlier cutover (the rows this cutover's own transaction wrote are its evidence)
                  OR EXISTS (SELECT 1 FROM wardah_internal.inventory_cutover_attestations_216 at
                             JOIN wardah_internal.inventory_cutover_runs_216 r ON r.id = at.cutover_id
                             WHERE at.entry_id::text = x.value->>'entry_id'
                               AND r.xact IS DISTINCT FROM pg_catalog.pg_current_xact_id_if_assigned())
                  OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_cls) y, jsonb_array_elements_text(y.value->'sle_ids') yi,
                                           jsonb_array_elements_text(x.value->'sle_ids') xi
                             WHERE y.value->>'kind' IN ('opening_entry', 'manual_movement') AND y.value <> x.value AND yi = xi
                               AND NOT (y.value->>'kind' = 'manual_movement'
                                        AND y.value->>'control_account_id' <> x.value->>'control_account_id'))
               THEN 'CUTOVER_OPENING_ENTRY_REUSED'
             WHEN jsonb_array_length(x.value->'sle_ids') = 0
                  OR o.n <> jsonb_array_length(x.value->'sle_ids')
                  OR (SELECT count(DISTINCT i) FROM jsonb_array_elements_text(x.value->'sle_ids') i) <> jsonb_array_length(x.value->'sle_ids')
               THEN 'CUTOVER_OPENING_ENTRY_SOURCE_MISMATCH'
             WHEN (x.value->>'amount')::numeric <> round((x.value->>'amount')::numeric, 2)
               THEN 'CUTOVER_CLASSIFICATION_NOT_HALALA'
             WHEN (x.value->>'amount')::numeric <> round(o.s, 2)
                  OR (SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l
                      WHERE l.entry_id = (x.value->>'entry_id')::uuid AND l.account_id = (x.value->>'control_account_id')::uuid)
                     <> (x.value->>'amount')::numeric
               THEN 'CUTOVER_OPENING_ENTRY_AMOUNT_MISMATCH'
             ELSE 'attested' END) ORDER BY x.value->>'entry_id'), '[]'::jsonb)
  INTO v_openings
  FROM jsonb_array_elements(v_cls) x
  -- the named rows that are rows of this kind, on the named control account, reproduced
  CROSS JOIN LATERAL (SELECT count(*) AS n, sum((c->>'svd')::numeric) AS s
                      FROM jsonb_array_elements(v_c) c
                      WHERE jsonb_typeof(x.value->'sle_ids') = 'array'
                        AND c->>'id' IN (SELECT jsonb_array_elements_text(x.value->'sle_ids'))
                        AND c->>'acc' = x.value->>'control_account_id' AND (c->>'ok')::boolean) o
  WHERE jsonb_typeof(x.value) = 'object' AND x.value->>'kind' = 'opening_entry';
  SELECT v_errors || COALESCE(array_agg(DISTINCT o->>'status'), '{}') INTO v_errors
  FROM jsonb_array_elements(v_openings) o WHERE o->>'status' <> 'attested';
  SELECT COALESCE(array_agg(DISTINCT i::uuid), '{}') INTO v_named
  FROM jsonb_array_elements(v_openings) o, jsonb_array_elements_text(o->'sle_ids') i WHERE o->>'status' = 'attested';
  SELECT COALESCE(jsonb_agg(jsonb_build_object('control_account_id', g.acc, 'sle_ids', to_jsonb(g.ids), 'svd_sum', g.s,
           'rows_ok', g.ok, 'amount', round(g.s, 2), 'voucher_types', to_jsonb(g.types)) ORDER BY g.acc), '[]'::jsonb)
  INTO v_manual
  FROM (SELECT (c->>'acc')::uuid AS acc, array_agg((c->>'id')::uuid ORDER BY (c->>'id')::uuid) AS ids,
               sum((c->>'svd')::numeric) AS s, bool_and((c->>'ok')::boolean) AS ok,
               array_agg(DISTINCT c->>'voucher_type' ORDER BY c->>'voucher_type') AS types
        FROM jsonb_array_elements(v_c) c
        WHERE NOT ((c->>'id')::uuid = ANY (v_named))
        GROUP BY (c->>'acc')::uuid) g;
  -- classify: the classification names exactly the group's rows and round2 of their sum
  SELECT COALESCE(jsonb_agg(m || jsonb_build_object(
           'classification', c.value,
           'status', CASE WHEN NOT (m->>'rows_ok')::boolean THEN 'rows_not_replayable'
                          WHEN c.value IS NULL THEN 'CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED'
                          ELSE 'classified' END) ORDER BY m->>'control_account_id'), '[]'::jsonb)
  INTO v_manual
  FROM jsonb_array_elements(v_manual) m
  LEFT JOIN LATERAL (SELECT x.value FROM jsonb_array_elements(v_cls) x
                     WHERE x.value->>'kind' = 'manual_movement'
                       AND x.value->>'control_account_id' = m->>'control_account_id' LIMIT 1) c ON true;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_manual) m WHERE m->>'status' = 'CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED') THEN
    v_blocking := v_blocking || 'CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED'::text;
  END IF;
  -- P2-3: a group with a row no writer reproduces blocks whatever its sum (two offsetting rows of net zero included)
  -- and whatever account residual is offered; it is never left out of the reconciliation silently
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_manual) m WHERE m->>'status' = 'rows_not_replayable') THEN
    v_blocking := v_blocking || 'CUTOVER_MANUAL_ROWS_NOT_REPLAYABLE'::text;
  END IF;
  FOR v_c IN SELECT x.value FROM jsonb_array_elements(v_cls) x WHERE x.value->>'kind' = 'manual_movement' LOOP
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_manual) m
                   WHERE m->>'control_account_id' = v_c->>'control_account_id' AND (m->>'rows_ok')::boolean
                     AND (SELECT array_agg(i ORDER BY i) FROM jsonb_array_elements_text(m->'sle_ids') i)
                         = (SELECT array_agg(i ORDER BY i) FROM jsonb_array_elements_text(COALESCE(v_c->'sle_ids', '[]'::jsonb)) i)) THEN
      v_errors := v_errors || 'CUTOVER_MANUAL_CLASSIFICATION_SOURCE_MISMATCH'::text;
    ELSIF (SELECT (m->>'amount')::numeric FROM jsonb_array_elements(v_manual) m
           WHERE m->>'control_account_id' = v_c->>'control_account_id') IS DISTINCT FROM (v_c->>'amount')::numeric THEN
      v_errors := v_errors || 'CUTOVER_MANUAL_CLASSIFICATION_AMOUNT_MISMATCH'::text;
    END IF;
  END LOOP;

  -- unlinked or differing historical issues: per order, the SLE rows against the WIP cost_material (paper t8-h item 2:
  -- 0.0001 per row); the order's WIP logs pass the per-key check t8-i below
  SELECT COALESCE(jsonb_agg(jsonb_build_object('mo_id', x.mo_id, 'sle_ids', to_jsonb(x.ids), 'svd_sum', x.s,
           'cost_material', x.cm, 'difference', -(x.s + x.cm), 'rows', x.n, 'bound', 0.0001 * x.n,
           'status', CASE WHEN abs(x.s + x.cm) <= 0.0001 * x.n THEN 'explained' ELSE 'CUTOVER_ISSUE_VALUE_UNEXPLAINED' END)
           ORDER BY x.mo_id), '[]'::jsonb)
  INTO v_issues
  FROM (SELECT COALESCE(a.mo_id, b.mo_id) AS mo_id, COALESCE(a.ids, '{}'::uuid[]) AS ids, COALESCE(a.s, 0) AS s,
               COALESCE(a.n, 0) AS n, COALESCE(b.cm, 0) AS cm
        FROM (SELECT r.voucher_id AS mo_id, array_agg(r.id ORDER BY r.id) AS ids, sum(r.svd) AS s, count(*) AS n
              FROM wardah_internal.inventory_gl_history_rows_216(p_org, v_has, v_cut.cutover_seq) h
              JOIN LATERAL (SELECT h.id, h.svd, s.voucher_id FROM public.stock_ledger_entries s WHERE s.id = h.id) r ON true
              WHERE h.issue GROUP BY r.voucher_id) a
        FULL JOIN (SELECT w.mo_id, sum(COALESCE(w.cost_material, 0)) AS cm FROM public.stage_wip_log w
                   WHERE w.org_id = p_org GROUP BY w.mo_id) b ON b.mo_id = a.mo_id) x
  WHERE x.n > 0 OR x.cm <> 0;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_issues) i WHERE i->>'status' = 'CUTOVER_ISSUE_VALUE_UNEXPLAINED') THEN
    v_blocking := v_blocking || 'CUTOVER_ISSUE_VALUE_UNEXPLAINED'::text;
  END IF;

  -- t8-c: drifting bins. The 214 rule (explained only when the replay reproduces the stored value, the last row's
  -- stock_value is that value, the drift is at most 0.0001 per row and no outgoing row is off), with the replay of 6.1
  -- (the same walk as the documents: owner condition of 2026-12-09) instead of inventory_gl_bin_replay_214. The 214
  -- replay is reported beside it (replay_214, outgoing_svd_mismatches_214): for a bin with no '214' row they are equal
  -- (acceptance B-parity); a bin with '214' rows is the owner's decision D1 (replay_order).
  WITH hrows AS MATERIALIZED (SELECT * FROM wardah_internal.inventory_gl_rows_216(p_org, v_has, v_cut.cutover_seq))
  SELECT COALESCE(jsonb_agg(jsonb_build_object('bin_id', d.id, 'warehouse_id', d.warehouse_id, 'product_id', d.product_id,
           'stock_value', d.v, 'sum_svd', d.s, 'drift', d.v - d.s, 'rows', d.n, 'replay', d.replay,
           'last_row_stock_value', d.last_sv, 'outgoing_rows', d.out_n, 'outgoing_svd_mismatches', d.bad,
           'replay_order', d.orders, 'replay_214', rp.replay_value, 'outgoing_svd_mismatches_214', rp.svd_mismatches,
           'alignment_sle_id', (SELECT s.id FROM public.stock_ledger_entries s
                                WHERE s.org_id = p_org AND s.warehouse_id = d.warehouse_id AND s.product_id = d.product_id
                                  AND s.voucher_type = 'Inventory Cutover Alignment'),
           'classification', (SELECT x.value FROM jsonb_array_elements(v_dcls) x WHERE x.value->>'bin_id' = d.id::text LIMIT 1),
           'status', CASE WHEN d.replay = d.v AND d.last_sv = d.v AND abs(d.v - d.s) <= 0.0001 * d.n
                               AND jsonb_array_length(d.bad) = 0
                            THEN 'explained_by_old_writer'
                          WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_dcls) x WHERE x.value->>'bin_id' = d.id::text)
                            THEN 'classified'
                          ELSE 'CUTOVER_BIN_DRIFT_UNEXPLAINED' END) ORDER BY d.id), '[]'::jsonb)
  INTO v_bins
  FROM (SELECT b.id, b.warehouse_id, b.product_id, COALESCE(b.stock_value, 0) AS v,
               COALESCE(sum(r.svd), 0) AS s, count(r.id) AS n,
               CASE WHEN count(r.id) = 0 THEN 0 ELSE (array_agg(r.replay_after ORDER BY r.walk_no DESC))[1] END AS replay,
               count(r.id) FILTER (WHERE r.qty < 0 AND r.voucher_type <> 'Stock Adjustment Reversal') AS out_n,
               COALESCE(jsonb_agg(jsonb_build_object('sle_id', r.id, 'recorded', r.svd, 'matched', r.matched,
                                                     'order_conflict', r.order_conflict) ORDER BY r.walk_no)
                        FILTER (WHERE r.writer IS NULL), '[]'::jsonb) AS bad,
               string_agg(DISTINCT r.writer, ',' ORDER BY r.writer) FILTER (WHERE r.writer IN ('pre_214', '214', 'either')) AS orders,
               (SELECT s.stock_value FROM public.stock_ledger_entries s
                WHERE s.org_id = p_org AND s.warehouse_id = b.warehouse_id AND s.product_id = b.product_id
                  AND (NOT v_has OR s.entry_seq IS NULL OR s.entry_seq <= v_cut.cutover_seq)
                  AND s.voucher_type <> 'Inventory Cutover Alignment'
                ORDER BY s.entry_seq IS NOT NULL DESC, s.entry_seq DESC, s.posting_datetime DESC, s.id DESC LIMIT 1) AS last_sv
        FROM public.bins b
        LEFT JOIN hrows r ON r.warehouse_id = b.warehouse_id AND r.product_id = b.product_id
        WHERE b.org_id = p_org
        GROUP BY b.id, b.warehouse_id, b.product_id, b.stock_value) d
  CROSS JOIN LATERAL wardah_internal.inventory_gl_bin_replay_214(p_org, d.warehouse_id, d.product_id, v_has, v_cut.cutover_seq) rp
  WHERE d.v <> d.s;
  -- every order conflict is listed (its rows are not reproduced: their bins and documents need the owner)
  SELECT COALESCE(jsonb_agg(jsonb_build_object('sle_id', r.id, 'entry_seq', r.entry_seq, 'matched', r.matched,
                                               'voucher_type', r.voucher_type, 'voucher_id', r.voucher_id) ORDER BY r.walk_no),
                  '[]'::jsonb)
  INTO v_conflicts
  FROM wardah_internal.inventory_gl_rows_216(p_org, v_has, v_cut.cutover_seq) r WHERE r.order_conflict;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_bins) b WHERE b->>'status' = 'CUTOVER_BIN_DRIFT_UNEXPLAINED') THEN
    v_blocking := v_blocking || 'CUTOVER_BIN_DRIFT_UNEXPLAINED'::text;
  END IF;
  FOR v_c IN SELECT x.value FROM jsonb_array_elements(v_dcls) x LOOP
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_bins) b
                   WHERE b->>'bin_id' = v_c->>'bin_id' AND b->>'status' = 'classified') THEN
      v_errors := v_errors || 'CUTOVER_CLASSIFICATION_INVALID'::text;
    ELSIF (SELECT (b->>'drift')::numeric FROM jsonb_array_elements(v_bins) b WHERE b->>'bin_id' = v_c->>'bin_id')
          IS DISTINCT FROM (v_c->>'amount')::numeric THEN
      v_errors := v_errors || 'CUTOVER_CLASSIFICATION_AMOUNT_MISMATCH'::text;
    END IF;
  END LOOP;

  -- per account (t8-b, t8-z): the 214 items, then the 216 items
  WITH hrows AS MATERIALIZED (
    SELECT * FROM wardah_internal.inventory_gl_history_rows_216(p_org, v_has, v_cut.cutover_seq)
  ), dparts AS (
    -- the explained documents per row account (P1-3: a document on several accounts)
    SELECT d->>'source' AS source, (d->>'doc_id')::uuid AS doc_id, (d->>'posted_account')::uuid AS posted_account,
           (pt->>'account_id')::uuid AS acc, (pt->>'svd_sum')::numeric AS s, (pt->>'share')::numeric AS share
    FROM jsonb_array_elements(v_docs) d, jsonb_array_elements(d->'parts') pt
    WHERE d->>'status' = 'historical_rounding'
  ), accts AS (
    SELECT u AS account_id FROM unnest(v_union) u
  ), bins AS (
    SELECT w.inventory_account_id AS acc, b.warehouse_id, b.product_id, COALESCE(b.stock_value, 0) AS v
    FROM public.bins b JOIN public.warehouses w ON w.id = b.warehouse_id WHERE b.org_id = p_org
  ), calc AS (
    SELECT a.account_id,
      COALESCE((SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
                WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = a.account_id
                  AND (NOT v_has OR g.entry_date < v_cut.cutover_date)), 0) AS ledger,
      COALESCE((SELECT sum(round(b.v, 2)) FROM bins b WHERE b.acc = a.account_id), 0) AS opening,
      COALESCE((SELECT sum(b.v) FROM bins b WHERE b.acc = a.account_id), 0) AS bins_value,
      COALESCE((SELECT sum(r.svd) FROM hrows r JOIN bins b ON b.warehouse_id = r.warehouse_id AND b.product_id = r.product_id
                WHERE b.acc = a.account_id), 0) AS svd_current,
      COALESCE((SELECT sum(r.svd) FROM hrows r WHERE r.acc = a.account_id), 0) AS svd_in_force,
      COALESCE((SELECT sum(r.svd) FROM hrows r WHERE r.acc = a.account_id AND r.issue), 0) AS issues,
      COALESCE((SELECT sum(l.debit - l.credit) FROM public.gl_entry_lines l JOIN public.gl_entries g ON g.id = l.entry_id
                WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = a.account_id
                  AND g.idempotency_key LIKE 'MATERIAL\_ISSUE:%'), 0) AS legacy,
      COALESCE((SELECT sum(dp.s - dp.share) FROM dparts dp WHERE dp.acc = a.account_id), 0) AS hist_docs,
      COALESCE((SELECT sum(dp.share) FROM dparts dp
                WHERE dp.acc = a.account_id AND dp.posted_account IS DISTINCT FROM dp.acc), 0)
      - COALESCE((SELECT sum(dp.share) FROM dparts dp
                  WHERE dp.posted_account = a.account_id AND dp.posted_account IS DISTINCT FROM dp.acc), 0) AS doc_reclass,
      COALESCE((SELECT sum((o->>'svd_sum')::numeric - (o->>'amount')::numeric) FROM jsonb_array_elements(v_openings) o
                WHERE o->>'status' = 'attested' AND (o->>'control_account_id')::uuid = a.account_id), 0) AS opening_entries,
      COALESCE((SELECT sum((m->>'svd_sum')::numeric) FROM jsonb_array_elements(v_manual) m
                WHERE (m->>'rows_ok')::boolean AND (m->>'control_account_id')::uuid = a.account_id), 0) AS manual,
      wardah_internal.inventory_gl_account_historical_214(p_org, a.account_id) AS historical,
      EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_openings_214 o WHERE o.org_id = p_org AND o.account_id = a.account_id) AS has_opening
    FROM accts a
  ), items AS (
    SELECT c.*, c.opening - c.bins_value AS bin_rounding, c.bins_value - c.svd_current AS bin_drift,
           c.svd_current - c.svd_in_force AS remap_transfer, c.issues - c.legacy AS unposted_issues,
           (c.opening - c.ledger) - ((c.opening - c.bins_value) + (c.bins_value - c.svd_current) + (c.svd_current - c.svd_in_force)
                                     + (c.issues - c.legacy) + c.hist_docs + c.doc_reclass + c.manual
                                     + c.opening_entries) AS unexplained,
           (SELECT x.value FROM jsonb_array_elements(v_cls) x
            WHERE COALESCE(x.value->>'kind', 'account_residual') = 'account_residual'
              AND x.value->>'control_account_id' = c.account_id::text LIMIT 1) AS cls
    FROM calc c
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'account_id', i.account_id, 'code', (SELECT ga.code FROM public.gl_accounts ga WHERE ga.id = i.account_id),
           'ledger', i.ledger, 'opening', i.opening, 'cutover_line', i.opening - i.ledger,
           'items', jsonb_build_object('bin_rounding', i.bin_rounding, 'bin_drift', i.bin_drift,
                                       'remap_transfer', i.remap_transfer, 'unposted_issues', i.unposted_issues,
                                       'legacy_completion_posted', i.legacy, 'historical_documents', i.hist_docs,
                                       'document_reclass', i.doc_reclass, 'manual_movements', i.manual,
                                       'opening_entries', i.opening_entries),
           'unexplained', i.unexplained, 'classification', i.cls,
           'historical', i.historical, 'has_opening', i.has_opening,
           'status', CASE WHEN v_mode = 'p2' AND NOT i.has_opening AND i.historical THEN 'CUTOVER_OPENING_MISSING'
                          WHEN i.unexplained <> 0 AND i.cls IS NOT NULL THEN 'classified'
                          WHEN i.unexplained <> 0 THEN 'CUTOVER_UNEXPLAINED_DIFFERENCE'
                          ELSE 'explained' END) ORDER BY i.account_id), '[]'::jsonb)
  INTO v_accounts FROM items i;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_accounts) a WHERE a->>'status' = 'CUTOVER_UNEXPLAINED_DIFFERENCE') THEN
    v_blocking := v_blocking || 'CUTOVER_UNEXPLAINED_DIFFERENCE'::text;
  END IF;
  SELECT COALESCE(jsonb_agg(a->'code'), '[]'::jsonb) INTO v_missing
  FROM jsonb_array_elements(v_accounts) a WHERE a->>'status' = 'CUTOVER_OPENING_MISSING';

  -- t8-i: every WIP log against the net of its own movements; the WIP account's items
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
                                 AND (NOT v_has OR g.entry_date < v_cut.cutover_date)), 0),
           'opening', COALESCE(sum(round(k.stored, 2)), 0), 'cost_material', COALESCE(sum(k.stored), 0),
           'rounding', COALESCE(sum(round(k.stored, 2)), 0) - COALESCE(sum(k.stored), 0))
  INTO v_wip_keys, v_wip FROM k;
  v_wip := v_wip || jsonb_build_object(
    'cutover_line', (v_wip->>'opening')::numeric - (v_wip->>'ledger')::numeric,
    'items', jsonb_build_object('opening_rounding', (v_wip->>'rounding')::numeric,
                                'issues', (v_wip->>'cost_material')::numeric,
                                'legacy_issue_entries', (SELECT COALESCE(sum((a->'items'->>'legacy_completion_posted')::numeric), 0)
                                                         FROM jsonb_array_elements(v_accounts) a)));
  v_wip := v_wip || jsonb_build_object('unexplained',
    (v_wip->>'cutover_line')::numeric - ((v_wip->'items'->>'opening_rounding')::numeric + (v_wip->'items'->>'issues')::numeric
                                          + (v_wip->'items'->>'legacy_issue_entries')::numeric),
    'classification', (SELECT x.value FROM jsonb_array_elements(v_cls) x
                       WHERE COALESCE(x.value->>'kind', 'account_residual') = 'account_residual'
                         AND x.value->>'control_account_id' = v_wip_acc::text LIMIT 1));
  v_wip := v_wip || jsonb_build_object('status',
    CASE WHEN v_wip_acc IS NULL THEN 'MATERIAL_ISSUE_MAPPING_MISSING'
         WHEN (v_wip->>'unexplained')::numeric <> 0 AND jsonb_typeof(v_wip->'classification') = 'object' THEN 'classified'
         WHEN (v_wip->>'unexplained')::numeric <> 0 THEN 'CUTOVER_UNEXPLAINED_DIFFERENCE'
         ELSE 'explained' END);
  IF v_wip->>'status' = 'CUTOVER_UNEXPLAINED_DIFFERENCE' THEN
    v_blocking := v_blocking || 'CUTOVER_UNEXPLAINED_DIFFERENCE'::text;
  END IF;
  IF jsonb_array_length(v_wip_keys) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_WIP_UNEXPLAINED'::text;
  END IF;
  IF jsonb_array_length(v_missing) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_OPENING_MISSING'::text;
  END IF;

  -- §4.3: draft entries on a control account or of a historical document (b3: posted or cancelled before the cutover)
  SELECT COALESCE(jsonb_agg(jsonb_build_object('entry_id', g.id, 'entry_number', g.entry_number, 'entry_date', g.entry_date,
           'idempotency_key', g.idempotency_key, 'reference_type', g.reference_type) ORDER BY g.entry_date, g.id), '[]'::jsonb)
  INTO v_drafts
  FROM public.gl_entries g
  WHERE g.org_id = p_org AND g.status = 'draft'
    AND (EXISTS (SELECT 1 FROM public.gl_entry_lines l WHERE l.entry_id = g.id
                 AND (l.account_id = ANY (v_union) OR l.account_id = v_wip_acc))
         OR g.idempotency_key LIKE 'GR\_RECEIPT:%' OR g.idempotency_key LIKE 'COGS\_DELIVERY:%');
  IF jsonb_array_length(v_drafts) > 0 THEN
    v_blocking := v_blocking || 'CUTOVER_DRAFT_CONTROL_ENTRIES'::text;
  END IF;

  -- classifications (t8-b): exact halala amounts, never on a control or rounding account, one per account
  -- (the two attestation kinds are checked above, against their own evidence)
  FOR v_c IN SELECT x.value FROM jsonb_array_elements(v_cls || v_dcls) x
             WHERE jsonb_typeof(x.value) <> 'object' OR COALESCE(x.value->>'kind', '') NOT IN ('opening_entry', 'document_writer') LOOP
    IF jsonb_typeof(v_c) <> 'object' OR NULLIF(btrim(COALESCE(v_c->>'reason', '')), '') IS NULL
       OR NOT pg_input_is_valid(COALESCE(v_c->>'account_id', ''), 'uuid')
       OR NOT pg_input_is_valid(COALESCE(v_c->>'amount', ''), 'numeric')
       OR COALESCE(v_c->>'kind', 'account_residual') NOT IN ('account_residual', 'manual_movement')
       OR NOT EXISTS (SELECT 1 FROM public.gl_accounts ga WHERE ga.id = (v_c->>'account_id')::uuid AND ga.org_id = p_org) THEN
      v_errors := v_errors || 'CUTOVER_CLASSIFICATION_INVALID'::text;
      CONTINUE;
    END IF;
    IF (v_c->>'amount')::numeric <> round((v_c->>'amount')::numeric, 2) THEN
      v_errors := v_errors || 'CUTOVER_CLASSIFICATION_NOT_HALALA'::text;
    END IF;
    IF (v_c->>'account_id')::uuid = ANY (v_union) OR (v_c->>'account_id')::uuid IS NOT DISTINCT FROM v_wip_acc
       OR (v_c->>'account_id')::uuid IS NOT DISTINCT FROM v_round_acc
       OR wardah_internal.inventory_gl_is_control_account_214(p_org, (v_c->>'account_id')::uuid)
       OR EXISTS (SELECT 1 FROM wardah_internal.rounding_accounts_used_214 ru
                  WHERE ru.org_id = p_org AND ru.account_id = (v_c->>'account_id')::uuid) THEN
      v_errors := v_errors || 'CUTOVER_CLASSIFICATION_ACCOUNT_FORBIDDEN'::text;
    END IF;
  END LOOP;
  IF (SELECT count(*) <> count(DISTINCT COALESCE(x.value->>'kind', 'account_residual') || ':' || COALESCE(x.value->>'control_account_id', ''))
      FROM jsonb_array_elements(v_cls) x
      WHERE jsonb_typeof(x.value) <> 'object' OR COALESCE(x.value->>'kind', '') NOT IN ('opening_entry', 'document_writer'))
     OR (SELECT count(*) <> count(DISTINCT (x.value->>'source') || ':' || (x.value->>'doc_id'))
         FROM jsonb_array_elements(v_attested) x)
     OR (SELECT count(*) <> count(DISTINCT x.value->>'bin_id') FROM jsonb_array_elements(v_dcls) x) THEN
    v_errors := v_errors || 'CUTOVER_CLASSIFICATION_INVALID'::text;
  END IF;
  FOR v_c IN SELECT x.value FROM jsonb_array_elements(v_cls) x
             WHERE COALESCE(x.value->>'kind', 'account_residual') = 'account_residual' LOOP
    IF v_c->>'control_account_id' = v_wip_acc::text THEN
      IF (v_wip->>'unexplained')::numeric IS DISTINCT FROM (v_c->>'amount')::numeric THEN
        v_errors := v_errors || 'CUTOVER_CLASSIFICATION_AMOUNT_MISMATCH'::text;
      END IF;
    ELSIF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_accounts) a WHERE a->>'account_id' = v_c->>'control_account_id') THEN
      v_errors := v_errors || 'CUTOVER_CLASSIFICATION_INVALID'::text;
    ELSIF (SELECT (a->>'unexplained')::numeric FROM jsonb_array_elements(v_accounts) a
           WHERE a->>'account_id' = v_c->>'control_account_id') IS DISTINCT FROM (v_c->>'amount')::numeric THEN
      v_errors := v_errors || 'CUTOVER_CLASSIFICATION_AMOUNT_MISMATCH'::text;
    END IF;
  END LOOP;

  -- the planned entry (§4.1 item 3): one line per control account, the classifications, the reclassifications of
  -- explained documents posted outside the union, and the rounding line
  SELECT COALESCE(jsonb_agg(l ORDER BY l->>'role', l->>'account_id'), '[]'::jsonb) INTO v_lines FROM (
    SELECT jsonb_build_object('account_id', a->>'account_id', 'amount', (a->>'cutover_line')::numeric, 'role', 'inventory') AS l
    FROM jsonb_array_elements(v_accounts) a WHERE (a->>'cutover_line')::numeric <> 0
    UNION ALL
    SELECT jsonb_build_object('account_id', v_wip_acc, 'amount', (v_wip->>'cutover_line')::numeric, 'role', 'wip')
    WHERE v_wip_acc IS NOT NULL AND (v_wip->>'cutover_line')::numeric <> 0
    UNION ALL
    SELECT jsonb_build_object('account_id', x.value->>'account_id', 'amount', -(x.value->>'amount')::numeric,
                              'role', CASE WHEN x.value->>'kind' = 'manual_movement' THEN 'manual_classification'
                                           ELSE 'classification' END,
                              'control_account_id', x.value->>'control_account_id', 'reason', x.value->>'reason')
    FROM jsonb_array_elements(v_cls) x WHERE pg_input_is_valid(COALESCE(x.value->>'amount', ''), 'numeric')
                                         AND (x.value->>'amount')::numeric <> 0
                                         -- attestations name evidence; they carry no line of their own
                                         AND COALESCE(x.value->>'kind', '') NOT IN ('opening_entry', 'document_writer')
    UNION ALL
    SELECT jsonb_build_object('account_id', x.value->>'account_id', 'amount', -(x.value->>'amount')::numeric,
                              'role', 'drift_classification', 'bin_id', x.value->>'bin_id', 'reason', x.value->>'reason')
    FROM jsonb_array_elements(v_dcls) x WHERE pg_input_is_valid(COALESCE(x.value->>'amount', ''), 'numeric')
                                          AND (x.value->>'amount')::numeric <> 0
    UNION ALL
    SELECT jsonb_build_object('account_id', x.pa, 'amount', -x.moved, 'role', 'document_reclass',
                              'source', x.source, 'doc_id', x.doc_id)
    FROM (SELECT d->>'posted_account' AS pa, d->>'source' AS source, d->>'doc_id' AS doc_id,
                 (SELECT COALESCE(sum((pt->>'share')::numeric), 0) FROM jsonb_array_elements(d->'parts') pt
                  WHERE pt->>'account_id' IS DISTINCT FROM d->>'posted_account') AS moved
          FROM jsonb_array_elements(v_docs) d
          WHERE d->>'status' = 'historical_rounding' AND NOT ((d->>'posted_account')::uuid = ANY (v_union))) x
    WHERE x.moved <> 0
  ) q;
  v_round := -(SELECT COALESCE(sum((l->>'amount')::numeric), 0) FROM jsonb_array_elements(v_lines) l);
  IF v_round <> 0 THEN
    v_lines := v_lines || jsonb_build_object('account_id', v_round_acc, 'amount', v_round, 'role', 'rounding');
  END IF;

  -- the components of the rounding line (§4.1أ; D2 kinds), each its contribution to it, with its source
  SELECT COALESCE(jsonb_agg(c ORDER BY c->>'kind', c->>'source_ref'), '[]'::jsonb) INTO v_components FROM (
    SELECT jsonb_build_object('kind', 'opening_rounding', 'source_ref', 'bin:' || b.id, 'sle_ids', '[]'::jsonb,
                              'amount', COALESCE(b.stock_value, 0) - round(COALESCE(b.stock_value, 0), 2)) AS c
    FROM public.bins b WHERE b.org_id = p_org AND COALESCE(b.stock_value, 0) <> round(COALESCE(b.stock_value, 0), 2)
    UNION ALL
    SELECT jsonb_build_object('kind', 'bin_drift', 'source_ref', 'bin:' || (b->>'bin_id'),
                              'sle_ids', CASE WHEN b->>'alignment_sle_id' IS NULL THEN '[]'::jsonb
                                              ELSE jsonb_build_array(b->>'alignment_sle_id') END,
                              'amount', (b->>'sum_svd')::numeric - (b->>'stock_value')::numeric)
    FROM jsonb_array_elements(v_bins) b WHERE b->>'status' = 'explained_by_old_writer'
    UNION ALL
    SELECT jsonb_build_object('kind', 'wip_opening_rounding', 'source_ref', 'wip:' || w.id, 'sle_ids', '[]'::jsonb,
                              'amount', COALESCE(w.cost_material, 0) - round(COALESCE(w.cost_material, 0), 2))
    FROM public.stage_wip_log w
    WHERE w.org_id = p_org AND COALESCE(w.cost_material, 0) <> round(COALESCE(w.cost_material, 0), 2)
    UNION ALL
    SELECT jsonb_build_object('kind', 'issue_value_difference', 'source_ref', 'mo:' || (i->>'mo_id'), 'sle_ids', i->'sle_ids',
                              'amount', (i->>'difference')::numeric)
    FROM jsonb_array_elements(v_issues) i WHERE (i->>'difference')::numeric <> 0
    UNION ALL
    SELECT jsonb_build_object('kind', 'historical_document', 'source_ref', (d->>'source') || ':' || (d->>'doc_id'),
                              'sle_ids', d->'sle_ids', 'amount', (d->>'item')::numeric)
    FROM jsonb_array_elements(v_docs) d WHERE d->>'status' = 'historical_rounding' AND (d->>'item')::numeric <> 0
    UNION ALL
    SELECT jsonb_build_object('kind', 'opening_entry_remainder', 'source_ref', 'opening_entry:' || (o->>'entry_id'),
                              'sle_ids', o->'sle_ids', 'amount', (o->>'amount')::numeric - (o->>'svd_sum')::numeric)
    FROM jsonb_array_elements(v_openings) o
    WHERE o->>'status' = 'attested' AND (o->>'amount')::numeric <> (o->>'svd_sum')::numeric
    UNION ALL
    SELECT jsonb_build_object('kind', 'manual_remainder', 'source_ref', 'manual:' || (m->>'control_account_id'),
                              'sle_ids', m->'sle_ids', 'amount', (m->>'amount')::numeric - (m->>'svd_sum')::numeric)
    FROM jsonb_array_elements(v_manual) m
    WHERE m->>'status' = 'classified' AND (m->>'amount')::numeric <> (m->>'svd_sum')::numeric
  ) q;
  -- internal consistency (paper t8-h item 2): with every residual zero or classified, the rounding line is the sum of
  -- the components; anything else is a defect of this computation and refuses
  IF cardinality(v_blocking) = 0 AND cardinality(v_errors) = 0
     AND v_round <> (SELECT COALESCE(sum((c->>'amount')::numeric), 0) FROM jsonb_array_elements(v_components) c) THEN
    v_blocking := v_blocking || 'CUTOVER_ROUNDING_NOT_EXPLAINED'::text;
  END IF;
  IF v_round <> 0 AND v_round_acc IS NULL THEN
    v_blocking := v_blocking || 'ROUNDING_DIFFERENCE_MAPPING_MISSING'::text;
  END IF;

  RETURN jsonb_build_object('org_id', p_org, 'mode', v_mode, 'cutover_date', v_date,
    'executed', CASE WHEN v_mode = 'p2' THEN jsonb_build_object('cutover_date', v_cut.cutover_date, 'cutover_seq', v_cut.cutover_seq) END,
    'ready', cardinality(v_blocking) = 0 AND cardinality(v_errors) = 0, 'blocking', to_jsonb(v_blocking),
    'classification_errors', to_jsonb(v_errors),
    'unconverted_writers', v_writers, 'warehouse_sources_diverging', v_sources,
    'warehouses_without_account', v_no_account,
    'accounts', v_accounts, 'bins_drift', v_bins, 'replay_order_conflicts', v_conflicts, 'wip', v_wip, 'wip_keys_unexplained', v_wip_keys,
    'accounts_missing_opening', v_missing,
    'historical_documents', v_docs, 'manual_movements', v_manual, 'issues', v_issues,
    'opening_entries', v_openings, 'rows_not_replayed', v_unreplayed, 'history_after_cutover_date', v_late,
    'journal', jsonb_build_object('journal_id', v_journal.id, 'code', v_journal.code, 'sequence_prefix', v_journal.sequence_prefix),
    'draft_control_entries', v_drafts,
    'planned_lines', v_lines, 'rounding', v_round, 'rounding_components', v_components,
    'rounding_components_sum', (SELECT COALESCE(sum((c->>'amount')::numeric), 0) FROM jsonb_array_elements(v_components) c));
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_cutover_state_216(uuid, date, jsonb, jsonb) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 8. The cutover report core (design §5 item 8): 214's items verbatim plus §4.2 and §4.3. After an execution through
-- 216 the report is the one stored with the cutover (the inputs it was taken from).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION wardah_internal.inventory_gl_cutover_report_core_214(p_org uuid, p_cutover_date date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_run wardah_internal.inventory_cutover_runs_216;
  v_cut wardah_internal.inventory_gl_cutover_214;
BEGIN
  SELECT * INTO v_run FROM wardah_internal.inventory_cutover_runs_216 WHERE org_id = p_org;
  IF FOUND THEN
    SELECT * INTO v_cut FROM wardah_internal.inventory_gl_cutover_214 WHERE org_id = p_org;
    RETURN v_cut.report || jsonb_build_object('mode', 'p2', 'ready', false,
      'blocking', jsonb_build_array('CUTOVER_ALREADY_EXECUTED'),
      'executed', jsonb_build_object('cutover_date', v_cut.cutover_date, 'cutover_seq', v_cut.cutover_seq,
                                     'entry_id', v_cut.entry_id, 'cutover_id', v_run.id),
      'report_basis', 'stored_at_execution');
  END IF;
  RETURN wardah_internal.inventory_cutover_state_216(p_org, p_cutover_date, '[]'::jsonb, '[]'::jsonb);
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_cutover_report_core_214(uuid, date) FROM PUBLIC, anon, authenticated, service_role;

-- 8.1 The canonical form of a classification list for the request fingerprint (P2-2): elements sorted by their text,
-- each one's sle_ids sorted. jsonb keeps object keys in one order already.
CREATE FUNCTION wardah_internal.inventory_cutover_canon_216(p jsonb)
RETURNS jsonb
LANGUAGE sql
IMMUTABLE
SET search_path TO ''
AS $fn$
  SELECT COALESCE(jsonb_agg(q.e ORDER BY q.e::text), '[]'::jsonb)
  FROM (SELECT CASE WHEN jsonb_typeof(x.value) = 'object' AND jsonb_typeof(x.value->'sle_ids') = 'array'
                    THEN x.value || jsonb_build_object('sle_ids', (SELECT COALESCE(jsonb_agg(i.value ORDER BY i.value::text), '[]'::jsonb)
                                                                    FROM jsonb_array_elements(x.value->'sle_ids') i))
                    ELSE x.value END AS e
        FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p) = 'array' THEN p ELSE '[]'::jsonb END) x) q
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_cutover_canon_216(jsonb) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 9. The cutover writing body (design §4.1, §4.1أ, §4.4, §4.5). The only body; no grant to any role. It re-checks
-- membership and the explicit grant itself. One cutover per transaction (owner 2026-12-09).
-- ---------------------------------------------------------------------------
CREATE FUNCTION wardah_internal.inventory_gl_cutover_execute_216(p_org uuid, p_cutover_date date, p_classifications jsonb,
                                                                 p_drift_classifications jsonb, p_idempotency_key text,
                                                                 p_lock_wait_ms integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_x xid8 := pg_catalog.pg_current_xact_id();
  v_key text := wardah_internal.mfg_text_norm_213(p_idempotency_key);
  v_cls jsonb := COALESCE(p_classifications, '[]'::jsonb);
  v_dcls jsonb := COALESCE(p_drift_classifications, '[]'::jsonb);
  v_saved text;
  v_found boolean;
  v_run wardah_internal.inventory_cutover_runs_216;
  v_state jsonb;
  v_lines jsonb;
  v_round numeric;
  v_round_acc uuid := wardah_internal.inventory_gl_event_account_214(p_org, 'ROUNDING_DIFFERENCE');
  v_wip_acc uuid := wardah_internal.inventory_gl_event_account_214(p_org, 'MATERIAL_ISSUE');
  v_entry uuid;
  v_res jsonb;
  v_seq bigint;
  v_run_id uuid := gen_random_uuid();
  v_after jsonb;
  v_result jsonb;
  v_r record;
  v_con text;
  v_n int;
  v_rebuilt jsonb;
  v_hash text;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org);
  PERFORM wardah_internal.require_explicit_grant_214(p_org, 'accounting.inventory_cutover.execute');
  IF p_cutover_date IS NULL OR v_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'CUTOVER_PARAMETERS_REQUIRED';
  END IF;
  IF p_lock_wait_ms IS NULL OR p_lock_wait_ms NOT BETWEEN 1 AND 30000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'CUTOVER_LOCK_WAIT_OUT_OF_RANGE';
  END IF;
  IF jsonb_typeof(v_cls) <> 'array' OR jsonb_typeof(v_dcls) <> 'array' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'CUTOVER_CLASSIFICATION_INVALID';
  END IF;
  -- P2-2: the fingerprint of the financial request; arrays in a canonical order (elements and their sle_ids sorted), so
  -- the same request in another order is the same request; any other date, amount, account, source or reason is not
  v_hash := md5(jsonb_build_object('cutover_date', p_cutover_date,
                                   'classifications', wardah_internal.inventory_cutover_canon_216(v_cls),
                                   'drift_classifications', wardah_internal.inventory_cutover_canon_216(v_dcls))::text);
  -- one cutover per transaction: another organization's cutover in this transaction refuses before any lock
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_cutover_runs_216 r WHERE r.xact = v_x AND r.org_id <> p_org) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_ONE_PER_TRANSACTION';
  END IF;

  -- §4.4: the wait limit applies to the gate alone, then the caller's setting is back before anything else
  v_saved := pg_catalog.current_setting('lock_timeout');
  PERFORM pg_catalog.set_config('lock_timeout', p_lock_wait_ms::text || 'ms', true);
  BEGIN
    PERFORM 1 FROM wardah_internal.inventory_gl_gates_214 WHERE org_id = p_org FOR UPDATE;
    v_found := FOUND;
  EXCEPTION WHEN lock_not_available THEN
    PERFORM pg_catalog.set_config('lock_timeout', v_saved, true);
    RAISE EXCEPTION USING ERRCODE = '55P03', MESSAGE = 'CUTOVER_GATE_BUSY';
  END;
  PERFORM pg_catalog.set_config('lock_timeout', v_saved, true);
  IF NOT v_found THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'INVENTORY_GL_GATE_MISSING';
  END IF;

  -- the key is recorded with success only: the same key with the same request replays the stored result (nothing
  -- written); the same key with another request is a conflict (P2-2); another key is refused
  SELECT * INTO v_run FROM wardah_internal.inventory_cutover_runs_216 WHERE org_id = p_org;
  IF FOUND THEN
    IF v_run.idempotency_key = v_key AND v_run.request_hash = v_hash THEN
      RETURN v_run.result || jsonb_build_object('idempotent_replay', true);
    ELSIF v_run.idempotency_key = v_key THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_IDEMPOTENCY_CONFLICT';
    END IF;
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_ALREADY_EXECUTED';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_cutover_214 c WHERE c.org_id = p_org) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_ALREADY_EXECUTED';
  END IF;

  v_state := wardah_internal.inventory_cutover_state_216(p_org, p_cutover_date, v_cls, v_dcls);
  IF jsonb_array_length(v_state->'classification_errors') > 0 THEN
    -- a malformed classification is named before any mismatch it also causes
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = COALESCE((SELECT e FROM jsonb_array_elements_text(v_state->'classification_errors') e
                          WHERE e IN ('CUTOVER_CLASSIFICATION_INVALID', 'CUTOVER_CLASSIFICATION_NOT_HALALA')
                          ORDER BY e = 'CUTOVER_CLASSIFICATION_NOT_HALALA' LIMIT 1),
                         v_state->'classification_errors'->>0),
      DETAIL = (v_state->'classification_errors')::text;
  END IF;
  IF NOT (v_state->>'ready')::boolean THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = v_state->'blocking'->>0,
      DETAIL = jsonb_build_object('blocking', v_state->'blocking', 'unconverted_writers', v_state->'unconverted_writers')::text;
  END IF;
  -- §4.1ب alignment (owner condition of 2026-12-09, acceptance AL1-AL6): every listed bin (explained by the old writer
  -- or classified) gets one row of zero quantity whose stock_value_difference is the bin's drift, dated the cutover date
  -- or the bin's last historical movement if later (history entered in the cutover month before the execution: an
  -- as-of balance never shows the alignment before the movements it aligns), written before the cutover row (mode none, no GL: the drift is already in the cutover entry, as its bin_drift
  -- component or its drift classification). After it, the sum of the recorded value changes of every bin equals its
  -- value, so every consumer of SLE sums (get_stock_balance_at_date, rpc_subledger_gl_reconciliation) reads the bins'
  -- value from that date on, and keeps it after later movements.
  INSERT INTO public.stock_ledger_entries (voucher_type, voucher_id, voucher_number, product_id, warehouse_id, posting_date,
                                           actual_qty, qty_after_transaction, incoming_rate, outgoing_rate, valuation_rate,
                                           stock_value, stock_value_difference, stock_queue, org_id, created_by)
  SELECT 'Inventory Cutover Alignment', v_run_id, 'INVENTORY_CUTOVER', b.product_id, b.warehouse_id,
         GREATEST(p_cutover_date, (SELECT max(s.posting_date) FROM public.stock_ledger_entries s
                                   WHERE s.org_id = p_org AND s.warehouse_id = b.warehouse_id AND s.product_id = b.product_id)),
         0, COALESCE(b.actual_qty, 0), 0, 0, COALESCE(b.valuation_rate, 0), COALESCE(b.stock_value, 0),
         (x->>'drift')::numeric, b.stock_queue, p_org, auth.uid()
  FROM jsonb_array_elements(v_state->'bins_drift') x
  JOIN public.bins b ON b.id = (x->>'bin_id')::uuid AND b.org_id = p_org
  ORDER BY b.id;
  -- the state after the alignment is the same state, its bin_drift components now sourced to their alignment rows
  v_after := wardah_internal.inventory_cutover_state_216(p_org, p_cutover_date, v_cls, v_dcls);
  IF NOT (v_after->>'ready')::boolean
     OR v_after->'planned_lines' IS DISTINCT FROM v_state->'planned_lines'
     OR v_after->'rounding' IS DISTINCT FROM v_state->'rounding'
     OR (SELECT jsonb_agg(c - 'sle_ids' ORDER BY c->>'kind', c->>'source_ref') FROM jsonb_array_elements(v_after->'rounding_components') c)
        IS DISTINCT FROM
        (SELECT jsonb_agg(c - 'sle_ids' ORDER BY c->>'kind', c->>'source_ref') FROM jsonb_array_elements(v_state->'rounding_components') c)
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_after->'bins_drift') x WHERE x->>'alignment_sle_id' IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_FINAL_CHECK_FAILED',
      DETAIL = 'the state changed with the alignment rows';
  END IF;
  v_state := v_after;
  v_lines := v_state->'planned_lines';
  v_round := (v_state->>'rounding')::numeric;

  -- the cutover entry (§4.1 item 3), dated the cutover date, registered as an inventory system entry
  IF jsonb_array_length(v_lines) > 0 THEN
    FOR v_r IN SELECT DISTINCT (l->>'account_id')::uuid AS account_id, l->>'role' AS role
               FROM jsonb_array_elements(v_lines) l ORDER BY 1, 2 LOOP
      PERFORM wardah_internal.inventory_gl_assert_postable_214(p_org, v_r.account_id, v_r.role);
    END LOOP;
    v_res := public.rpc_create_journal_entry(jsonb_build_object(
      'org_id', p_org, 'entry_date', p_cutover_date, 'idempotency_key', 'INVENTORY_CUTOVER:' || p_org::text,
      'journal_id', v_state->'journal'->>'journal_id',
      'reference_type', 'INVENTORY_CUTOVER', 'reference_number', v_key,
      'description', 'Inventory GL cutover (P2, t10-b)',
      'lines', (SELECT jsonb_agg(jsonb_build_object('account_id', l->>'account_id',
                                   'debit', GREATEST((l->>'amount')::numeric, 0), 'credit', GREATEST(-(l->>'amount')::numeric, 0),
                                   'description', COALESCE(l->>'reason', l->>'role')) ORDER BY o)
                FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS t(l, o)),
      'auto_post', true));
    IF COALESCE((v_res->>'duplicate')::boolean, false) THEN
      RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_ALREADY_EXECUTED';
    END IF;
    v_entry := (v_res->>'entry_id')::uuid;
    INSERT INTO wardah_internal.inventory_gl_system_entries_214(entry_id, org_id, source, source_ref)
    VALUES (v_entry, p_org, 'inventory_cutover', v_key);
  END IF;

  -- cutover_seq: the last movement of the organization before the cutover (the gate holds every writer)
  SELECT max(s.entry_seq) INTO v_seq FROM public.stock_ledger_entries s WHERE s.org_id = p_org;
  INSERT INTO wardah_internal.inventory_gl_cutover_214(org_id, cutover_date, cutover_seq, entry_id, report, executed_by, idempotency_key)
  VALUES (p_org, p_cutover_date, v_seq, v_entry, v_state, auth.uid(), v_key);
  INSERT INTO wardah_internal.inventory_gl_openings_214(org_id, account_id, role, opening, ledger_before)
  SELECT p_org, (a->>'account_id')::uuid, 'inventory', (a->>'opening')::numeric, (a->>'ledger')::numeric
  FROM jsonb_array_elements(v_state->'accounts') a;
  INSERT INTO wardah_internal.inventory_gl_openings_214(org_id, account_id, role, opening, ledger_before)
  VALUES (p_org, v_wip_acc, 'wip', (v_state->'wip'->>'opening')::numeric, (v_state->'wip'->>'ledger')::numeric);
  INSERT INTO wardah_internal.inventory_gl_cutover_classifications_214(org_id, kind, control_account_id, bin_id, amount, account_id, reason, approved_by)
  SELECT p_org, 'account_residual', (x->>'control_account_id')::uuid, NULL, (x->>'amount')::numeric, (x->>'account_id')::uuid,
         x->>'reason', auth.uid()
  FROM jsonb_array_elements(v_cls) x WHERE COALESCE(x->>'kind', 'account_residual') = 'account_residual'
  UNION ALL
  SELECT p_org, 'bin_drift', NULL, (x->>'bin_id')::uuid, (x->>'amount')::numeric, (x->>'account_id')::uuid, x->>'reason', auth.uid()
  FROM jsonb_array_elements(v_dcls) x;

  v_result := jsonb_build_object('success', true, 'cutover_id', v_run_id, 'org_id', p_org, 'cutover_date', p_cutover_date,
    'cutover_seq', v_seq, 'entry_id', v_entry, 'rounding', v_round,
    'rounding_components', jsonb_array_length(v_state->'rounding_components'), 'lock_wait_ms', p_lock_wait_ms);
  INSERT INTO wardah_internal.inventory_cutover_runs_216(id, org_id, cutover_date, cutover_seq, entry_id, idempotency_key,
                                                         request_hash, lock_wait_ms, result, executed_by)
  VALUES (v_run_id, p_org, p_cutover_date, v_seq, v_entry, v_key, v_hash, p_lock_wait_ms, v_result, auth.uid());
  INSERT INTO wardah_internal.inventory_cutover_attestations_216(org_id, cutover_id, kind, control_account_id, entry_id, amount,
                                                                 sle_ids, reason, approved_by)
  SELECT p_org, v_run_id, 'opening_entry', (o->>'control_account_id')::uuid, (o->>'entry_id')::uuid, (o->>'amount')::numeric,
         ARRAY(SELECT i::uuid FROM jsonb_array_elements_text(o->'sle_ids') i ORDER BY 1), o->>'reason', auth.uid()
  FROM jsonb_array_elements(v_state->'opening_entries') o WHERE o->>'status' = 'attested';
  INSERT INTO wardah_internal.inventory_cutover_attestations_216(org_id, cutover_id, kind, source, doc_id, writer, evidence,
                                                                 reason, approved_by)
  SELECT p_org, v_run_id, 'document_writer', x->>'source', (x->>'doc_id')::uuid, x->>'writer', x->>'evidence', x->>'reason', auth.uid()
  FROM jsonb_array_elements(v_cls) x WHERE x->>'kind' = 'document_writer';
  INSERT INTO wardah_internal.inventory_cutover_manual_classifications_216(org_id, cutover_id, control_account_id, account_id,
                                                                           amount, sle_ids, reason, approved_by)
  SELECT p_org, v_run_id, (x->>'control_account_id')::uuid, (x->>'account_id')::uuid, (x->>'amount')::numeric,
         ARRAY(SELECT i::uuid FROM jsonb_array_elements_text(x->'sle_ids') i ORDER BY 1), x->>'reason', auth.uid()
  FROM jsonb_array_elements(v_cls) x WHERE x->>'kind' = 'manual_movement';

  -- §4.1أ: the components at full precision, each with its source
  BEGIN
    INSERT INTO wardah_internal.inventory_cutover_rounding_components_216(org_id, cutover_id, entry_id, kind, source_ref, sle_ids, amount)
    SELECT p_org, v_run_id, v_entry, c->>'kind', c->>'source_ref',
           ARRAY(SELECT i::uuid FROM jsonb_array_elements_text(c->'sle_ids') i ORDER BY 1), (c->>'amount')::numeric
    FROM jsonb_array_elements(v_state->'rounding_components') WITH ORDINALITY AS t(c, o) ORDER BY o;
  EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS v_con = CONSTRAINT_NAME;
    IF v_con = 'inventory_cutover_rounding_components_216_amount_check' THEN
      RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'CUTOVER_ROUNDING_COMPONENT_SCALE';
    ELSIF v_con IN ('inventory_cutover_rounding_components_216_check', 'inventory_cutover_rounding_components_216_source_ref_check') THEN
      RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'CUTOVER_ROUNDING_COMPONENT_SOURCE_MISSING';
    END IF;
    RAISE;
  END;
  IF v_round <> 0 THEN
    INSERT INTO wardah_internal.inventory_gl_rounding_sources_214(org_id, entry_id, amount, sle_ids)
    VALUES (p_org, v_entry, v_round,
            ARRAY(SELECT DISTINCT i::uuid FROM jsonb_array_elements(v_state->'rounding_components') c,
                  jsonb_array_elements_text(c->'sle_ids') i ORDER BY 1));
    INSERT INTO wardah_internal.rounding_accounts_used_214(org_id, account_id, source)
    VALUES (p_org, v_round_acc, 'posting') ON CONFLICT DO NOTHING;
  END IF;

  -- final checks inside the transaction; any refusal rolls the whole cutover back
  -- (c) link (review 5): every component row this transaction wrote belongs to this organization, this cutover and
  -- the actual cutover entry (NULL included)
  SELECT count(*) INTO v_n FROM wardah_internal.inventory_cutover_rounding_components_216 c
  WHERE c.created_xact = v_x
    AND (c.org_id <> p_org OR c.cutover_id <> v_run_id OR c.entry_id IS DISTINCT FROM v_entry);
  IF v_n > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH';
  END IF;
  -- (a) evidence (review 4): stored = rebuilt from the sources (never read from the components table), both ways,
  -- duplicates counted
  v_rebuilt := wardah_internal.inventory_cutover_state_216(p_org, p_cutover_date, v_cls, v_dcls)->'rounding_components';
  SELECT count(*) INTO v_n FROM (
    (SELECT c.kind, c.source_ref, ARRAY(SELECT i FROM unnest(c.sle_ids) i ORDER BY 1) AS ids, c.amount
     FROM wardah_internal.inventory_cutover_rounding_components_216 c WHERE c.org_id = p_org AND c.cutover_id = v_run_id
     EXCEPT ALL
     SELECT j->>'kind', j->>'source_ref', ARRAY(SELECT i::uuid FROM jsonb_array_elements_text(j->'sle_ids') i ORDER BY 1),
            (j->>'amount')::numeric
     FROM jsonb_array_elements(v_rebuilt) j)
    UNION ALL
    (SELECT j->>'kind', j->>'source_ref', ARRAY(SELECT i::uuid FROM jsonb_array_elements_text(j->'sle_ids') i ORDER BY 1),
            (j->>'amount')::numeric
     FROM jsonb_array_elements(v_rebuilt) j
     EXCEPT ALL
     SELECT c.kind, c.source_ref, ARRAY(SELECT i FROM unnest(c.sle_ids) i ORDER BY 1), c.amount
     FROM wardah_internal.inventory_cutover_rounding_components_216 c WHERE c.org_id = p_org AND c.cutover_id = v_run_id)
  ) d;
  IF v_n > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_ROUNDING_COMPONENTS_MISMATCH';
  END IF;
  -- (b) sum: the components = the rounding line of the entry as written (0 without an entry or a rounding line); and
  -- every control account (union and WIP) now holds exactly its opening
  IF (SELECT COALESCE(sum(c.amount), 0) FROM wardah_internal.inventory_cutover_rounding_components_216 c
      WHERE c.org_id = p_org AND c.cutover_id = v_run_id)
     <> (SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l
         WHERE v_entry IS NOT NULL AND l.entry_id = v_entry AND l.account_id = v_round_acc)
     OR EXISTS (SELECT 1 FROM wardah_internal.inventory_gl_openings_214 o
                WHERE o.org_id = p_org
                  AND o.opening <> (SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_entry_lines l
                                    JOIN public.gl_entries g ON g.id = l.entry_id
                                    WHERE g.org_id = p_org AND g.status = 'posted' AND l.account_id = o.account_id))
     OR EXISTS (SELECT 1 FROM public.gl_entry_lines l WHERE v_entry IS NOT NULL AND l.entry_id = v_entry
                AND (l.debit <> round(l.debit, 2) OR l.credit <> round(l.credit, 2)))
     -- (d) alignment: every bin of the organization is the sum of its recorded value changes up to the cutover
     OR EXISTS (SELECT 1 FROM public.bins b
                WHERE b.org_id = p_org
                  AND COALESCE(b.stock_value, 0) <> (SELECT COALESCE(sum(s.stock_value_difference), 0)
                                                     FROM public.stock_ledger_entries s
                                                     WHERE s.org_id = p_org AND s.warehouse_id = b.warehouse_id
                                                       AND s.product_id = b.product_id
                                                       AND (s.entry_seq IS NULL OR s.entry_seq <= v_seq))) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'CUTOVER_FINAL_CHECK_FAILED';
  END IF;

  INSERT INTO public.audit_logs(org_id, user_id, action, entity_type, entity_id, new_data, metadata)
  VALUES (p_org, auth.uid(), 'accounting.inventory_cutover.execute', 'inventory_cutover', v_run_id::text, v_result,
          jsonb_build_object('source', 'inventory_gl_cutover_execute_216', 'migration', 216, 'idempotency_key', v_key));
  RETURN v_result;
END
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_cutover_execute_216(uuid, date, jsonb, jsonb, text, integer)
  FROM PUBLIC, anon, authenticated, service_role;

-- 9.1 The old signature (§4.5 item 2): guards first, then the body with the default wait of 5000 ms (b6). ACL kept.
CREATE OR REPLACE FUNCTION public.rpc_execute_inventory_gl_cutover_214(p_org_id uuid, p_cutover_date date,
  p_classifications jsonb DEFAULT '[]'::jsonb, p_drift_classifications jsonb DEFAULT '[]'::jsonb,
  p_idempotency_key text DEFAULT NULL::text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.require_explicit_grant_214(p_org_id, 'accounting.inventory_cutover.execute');
  RETURN wardah_internal.inventory_gl_cutover_execute_216(p_org_id, p_cutover_date, p_classifications,
                                                          p_drift_classifications, p_idempotency_key, 5000);
END
$fn$;

-- 9.2 The overload with the gate wait (§4.5 item 3): six arguments, the last without a default, so five arguments
-- always resolve to the old signature. Same guards and grants.
CREATE FUNCTION public.rpc_execute_inventory_gl_cutover_214(p_org_id uuid, p_cutover_date date, p_classifications jsonb,
  p_drift_classifications jsonb, p_idempotency_key text, p_lock_wait_ms integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
BEGIN
  PERFORM public.wardah_assert_org_member(p_org_id);
  PERFORM wardah_internal.require_explicit_grant_214(p_org_id, 'accounting.inventory_cutover.execute');
  IF p_lock_wait_ms IS NULL OR p_lock_wait_ms NOT BETWEEN 1 AND 30000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'CUTOVER_LOCK_WAIT_OUT_OF_RANGE';
  END IF;
  RETURN wardah_internal.inventory_gl_cutover_execute_216(p_org_id, p_cutover_date, p_classifications,
                                                          p_drift_classifications, p_idempotency_key, p_lock_wait_ms);
END
$fn$;
REVOKE ALL ON FUNCTION public.rpc_execute_inventory_gl_cutover_214(uuid, date, jsonb, jsonb, text, integer)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_execute_inventory_gl_cutover_214(uuid, date, jsonb, jsonb, text, integer) TO authenticated;

-- ---------------------------------------------------------------------------
-- 10. The unconverted-writer detector (design §5 item 6): the transitive closure of the call graph. A function is an
-- unconverted writer when it does not take the 214 gate itself and either writes SLE rows (an INSERT or a stock
-- helper) or calls an unconverted writer, through any number of wrappers (the 214 body read direct writers only and
-- missed rpc_manual_stock_movement). Any function that builds SQL with EXECUTE and names the SLE table or a stock
-- helper without taking the gate is listed too, outside an explicit read-only list.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION wardah_internal.inventory_gl_unconverted_writers_214()
RETURNS SETOF text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $fn$
  WITH RECURSIVE f AS (
    SELECT p.oid, p.proname::text AS proname, p.prosrc,
           (p.prosrc ~ 'inventory_gl_(writer_begin|gate_take)_214'
            -- the cutover holds the gate exclusively (its alignment rows, §4.1ب)
            OR p.prosrc ~* 'from\s+wardah_internal\.inventory_gl_gates_214\s+where\s+org_id\s*=\s*p_org\s+for\s+update') AS gated
    FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname IN ('public', 'wardah_internal')
      AND p.proname !~ '^wardah_apply_stock_'
      AND p.proname <> 'inventory_gl_unconverted_writers_214'
  ), w AS (
    SELECT f.oid, f.proname FROM f
    WHERE NOT f.gated
      AND (f.prosrc ~* 'insert\s+into\s+(public\.)?stock_ledger_entries' OR f.prosrc ~ 'wardah_apply_stock_(incoming|outgoing)')
    UNION
    SELECT c.oid, c.proname FROM w JOIN f c ON NOT c.gated AND c.oid <> w.oid
      AND c.prosrc ~* ('\m' || w.proname || '\M\s*\(')
  )
  SELECT p.oid::regprocedure::text FROM pg_catalog.pg_proc p WHERE p.oid IN (SELECT w.oid FROM w)
  UNION
  SELECT p.oid::regprocedure::text
  FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'wardah_internal')
    AND p.prosrc ~* '(^|[^.[:alnum:]_])execute\s+(?!(on|function|procedure)\M)' AND p.prosrc ~* '(stock_ledger_entries|wardah_apply_stock_)'
    AND p.prosrc !~ 'inventory_gl_(writer_begin|gate_take)_214'
    AND p.prosrc !~* 'from\s+wardah_internal\.inventory_gl_gates_214\s+where\s+org_id\s*=\s*p_org\s+for\s+update'
    AND p.proname NOT IN ('inventory_gl_unconverted_writers_214', 'rpc_subledger_gl_reconciliation')
    AND p.proname !~ '^wardah_apply_stock_'
    AND p.prolang = (SELECT l.oid FROM pg_catalog.pg_language l WHERE l.lanname = 'plpgsql')
  ORDER BY 1
$fn$;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_unconverted_writers_214() FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 11. Postflight.
-- ---------------------------------------------------------------------------
DO $postflight$
DECLARE
  v_list text;
BEGIN
  SELECT string_agg(w, ', ') INTO v_list FROM wardah_internal.inventory_gl_unconverted_writers_214() w;
  IF v_list IS NOT NULL THEN
    RAISE EXCEPTION 'M216_POSTFLIGHT_UNCONVERTED_WRITER: %', v_list;
  END IF;
  IF (SELECT proacl::text FROM pg_proc WHERE oid = 'public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text,integer)'::regprocedure)
     IS DISTINCT FROM (SELECT proacl::text FROM pg_proc WHERE oid = 'public.rpc_execute_inventory_gl_cutover_214(uuid,date,jsonb,jsonb,text)'::regprocedure) THEN
    RAISE EXCEPTION 'M216_POSTFLIGHT_EXECUTE_ACL_DIVERGES';
  END IF;
  IF has_function_privilege('authenticated', 'wardah_internal.inventory_gl_cutover_execute_216(uuid,date,jsonb,jsonb,text,integer)', 'EXECUTE')
     OR has_function_privilege('anon', 'wardah_internal.inventory_gl_cutover_execute_216(uuid,date,jsonb,jsonb,text,integer)', 'EXECUTE')
     OR has_function_privilege('service_role', 'wardah_internal.inventory_gl_cutover_execute_216(uuid,date,jsonb,jsonb,text,integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'wardah_internal.inventory_doc_post_p2_216(uuid,text,uuid,text,date,jsonb,text,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'M216_POSTFLIGHT_INTERNAL_GRANTED';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(ARRAY['public.rpc_post_goods_receipt(jsonb)', 'public.rpc_post_delivery_note(jsonb)',
                                        'public.rpc_submit_stock_adjustment(uuid)', 'public.rpc_cancel_stock_adjustment(uuid,text)',
                                        'public.rpc_manual_stock_movement_v2(jsonb)']) s
             WHERE (SELECT prosrc FROM pg_proc WHERE oid = s::regprocedure) !~ 'inventory_gl_writer_begin_214') THEN
    RAISE EXCEPTION 'M216_POSTFLIGHT_WRITER_NOT_GATED';
  END IF;
  -- pinned and unchanged
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'wardah_internal.inventory_gl_recon_p2_214(uuid,date)'::regprocedure) <> '802bc3656be8d1aefa6dede4fb608b7f'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'wardah_internal.inventory_gl_sle_before_insert_214()'::regprocedure) <> '3ef263b28cd5fb8f269af2dd20bf908c'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'wardah_internal.inventory_gl_bin_replay_214(uuid,uuid,uuid,boolean,bigint)'::regprocedure) <> 'f0128f85d6fd682b69078d4281cbbafb'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.rpc_manual_stock_movement(uuid,numeric,text,uuid,text)'::regprocedure) <> 'a01fb61e8e0cd31f3b3012df5f02095c' THEN
    RAISE EXCEPTION 'M216_POSTFLIGHT_PINNED_BODY_CHANGED';
  END IF;
END
$postflight$;

-- ---------------------------------------------------------------------------
-- 12. Privileges restated after the last DO block (the definer-guard scanner treats a DO block as ACL-unknown; the
-- catalog already holds exactly this — the postflight above checks it).
-- ---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION wardah_internal.inventory_cutover_xact_guard_216() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_doc_event_account_216(uuid, text, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_doc_side_216(uuid, text, uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_doc_replay_result_216(uuid, text, uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_doc_post_p2_216(uuid, text, uuid, text, date, jsonb, text, text, text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.stock_adjustment_correction_guard_216() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_cutover_state_216(uuid, date, jsonb, jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_cutover_report_core_214(uuid, date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION wardah_internal.inventory_gl_unconverted_writers_214() FROM PUBLIC, anon, authenticated, service_role;
