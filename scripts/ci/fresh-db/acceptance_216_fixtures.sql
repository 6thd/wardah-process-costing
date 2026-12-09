-- Fixtures for Migration 216 (inside the caller's transaction; no BEGIN here). Run from scripts/ci/fresh-db as the owner
-- on a Fresh DB through 216 (or through 215 for the RED steps that only need the history).
--
-- Base: acceptance_214_fixtures.sql (organization G, accounts 1310/1320/1340/1399/3200/5990/5991, warehouses WA (1310)
-- and WB (1320), products P1 and P2 (Weighted Average), MO1 at stage S1, users a1..a8). 215 refuses a cost policy version
-- without FG receipt rules and its pin event; the 214 fixtures insert one version and one order, which are not the subject
-- here, so the two 215 triggers are disabled for the fixture statements only and enabled again right after (the version is
-- the fixture of 214, not a 216 case).
--
-- Added here: 2101 GRNI, 4100 sales, 4910 stock gain, 5110 COGS, 5910 stock loss; event mappings GR_RECEIPT 1310/2101,
-- COGS_DELIVERY 5110/1310, ROUNDING_DIFFERENCE 5990/5990; vendor V1, customer C1, sales invoice SI1 (P1 and P2, 1000 kg
-- each), products P3 and P5 (Weighted Average) and P4 (FIFO); P1 and P2 are reserved for MO1 (no delivery). a5 holds the explicit cutover key, a8 reads reports.
-- Users: a6 org admin submits / cancels adjustments; a1 posts receipts, deliveries and manual movements.
ALTER TABLE wardah_internal.mfg_cost_policy_versions DISABLE TRIGGER zz_mfg_cost_policy_versions_fg_rules_215;
ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER zz_mo_cost_policy_pins_fg_pin_215;
\i acceptance_214_fixtures.sql
ALTER TABLE wardah_internal.mfg_cost_policy_versions ENABLE TRIGGER zz_mfg_cost_policy_versions_fg_rules_215;
ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE TRIGGER zz_mo_cost_policy_pins_fg_pin_215;
-- pg_temp.fx leaves the last caller's claims in the transaction: the owner statements below run without a caller
SELECT set_config('request.jwt.claim.sub', '', true) IS NULL AS c1, set_config('request.jwt.claims', '', true) IS NULL AS c2 \gset

INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('52140214-0000-0000-0000-000000002101', '52140214-0000-0000-0000-0000000000a1', '2101', 'GRNI', 'LIABILITY', 'current', 'CREDIT'),
  ('52140214-0000-0000-0000-000000004100', '52140214-0000-0000-0000-0000000000a1', '4100', 'Sales', 'REVENUE', 'revenue', 'CREDIT'),
  ('52140214-0000-0000-0000-000000004910', '52140214-0000-0000-0000-0000000000a1', '4910', 'Stock gain', 'REVENUE', 'other', 'CREDIT'),
  ('52140214-0000-0000-0000-000000005110', '52140214-0000-0000-0000-0000000000a1', '5110', 'COGS', 'EXPENSE', 'expense', 'DEBIT'),
  ('52140214-0000-0000-0000-000000005910', '52140214-0000-0000-0000-0000000000a1', '5910', 'Stock loss', 'EXPENSE', 'expense', 'DEBIT');
INSERT INTO public.gl_event_mappings (org_id, event_code, debit_account_code, credit_account_code) VALUES
  ('52140214-0000-0000-0000-0000000000a1', 'GR_RECEIPT', '1310', '2101'),
  ('52140214-0000-0000-0000-0000000000a1', 'COGS_DELIVERY', '5110', '1310'),
  ('52140214-0000-0000-0000-0000000000a1', 'ROUNDING_DIFFERENCE', '5990', '5990');
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT '52140214-0000-0000-0000-0000000000c5', id FROM public.permissions WHERE permission_key = 'accounting.inventory_cutover.execute';
-- the active journal that numbers G's entries (owner decision of 2026-12-09 20:04Z: a cutover needs one)
INSERT INTO public.journals (id, org_id, code, name, journal_type, sequence_prefix, is_active) VALUES
  ('52160216-0000-0000-0000-0000000000d1', '52140214-0000-0000-0000-0000000000a1', 'GL216-GJ', 'General G', 'general', 'G216', true);

INSERT INTO public.vendors (id, org_id, code, name) VALUES
  ('52160216-0000-0000-0000-0000000000b1', '52140214-0000-0000-0000-0000000000a1', 'V216', 'Vendor 216');
INSERT INTO public.customers (id, org_id, code, name) VALUES
  ('52160216-0000-0000-0000-0000000000b2', '52140214-0000-0000-0000-0000000000a1', 'C216', 'Customer 216');
INSERT INTO public.items (id, org_id, code, name) VALUES
  ('52160216-0000-0000-0000-0000000002f3', '52140214-0000-0000-0000-0000000000a1', 'GL216-P3', 'Film 3'),
  ('52160216-0000-0000-0000-0000000002f4', '52140214-0000-0000-0000-0000000000a1', 'GL216-P4', 'Film 4 (FIFO)'),
  ('52160216-0000-0000-0000-0000000002f5', '52140214-0000-0000-0000-0000000000a1', 'GL216-P5', 'Film 5');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL),
       (CASE WHEN i.code = 'GL216-P4' THEN 'FIFO' ELSE 'Weighted Average' END)::public.valuation_method_enum, true
FROM public.items i WHERE i.id IN ('52160216-0000-0000-0000-0000000002f3', '52160216-0000-0000-0000-0000000002f4',
                                  '52160216-0000-0000-0000-0000000002f5');
INSERT INTO public.sales_invoices (id, org_id, invoice_number, customer_id, subtotal, total_amount) VALUES
  ('52160216-0000-0000-0000-0000000005a1', '52140214-0000-0000-0000-0000000000a1', 'SI-216-1', '52160216-0000-0000-0000-0000000000b2', 0, 0);
INSERT INTO public.sales_invoice_lines (id, org_id, invoice_id, line_number, product_id, quantity, unit_price)
SELECT ('52160216-0000-0000-0000-0000000005b' || n)::uuid, '52140214-0000-0000-0000-0000000000a1', '52160216-0000-0000-0000-0000000005a1',
       n, p::uuid, 100000, 1
FROM (VALUES (1, '52140214-0000-0000-0000-0000000002f1'), (2, '52140214-0000-0000-0000-0000000002f2'),
             (3, '52160216-0000-0000-0000-0000000002f3'), (4, '52160216-0000-0000-0000-0000000002f4'),
             (5, '52160216-0000-0000-0000-0000000002f5')) v(n, p);

-- ------------------------------------------------------------------------------------------------------------
-- Writer eras (acceptance_216_old_bodies.sql): pg_temp.era('pre_214') installs the helpers as they were before 214;
-- pg_temp.era('215') the helpers after 214 and the five writers as 215 left them; pg_temp.era('216') restores the
-- bodies of this database (captured at load). Every install is checked against its md5.
-- ------------------------------------------------------------------------------------------------------------
\i acceptance_216_old_bodies.sql
INSERT INTO t216_bodies (era, sig, md5, def)
SELECT '216', s.sig, md5(p.prosrc), pg_get_functiondef(p.oid)
FROM (SELECT DISTINCT sig FROM t216_bodies) s JOIN pg_proc p ON p.oid = s.sig::regprocedure;
CREATE FUNCTION pg_temp.era(p_era text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM t216_bodies b
           WHERE b.era = p_era OR (p_era IN ('pre_214', '215') AND b.era = 'writers'
                                   AND NOT EXISTS (SELECT 1 FROM t216_bodies x WHERE x.era = p_era AND x.sig = b.sig))
  LOOP
    EXECUTE r.def;
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure) <> r.md5 THEN
      RAISE EXCEPTION 'T216_ERA_BODY_MISMATCH % %', p_era, r.sig;
    END IF;
  END LOOP;
END
$fn$;

-- ------------------------------------------------------------------------------------------------------------
-- Document helpers (as a1 unless said otherwise). Dates default to the local date of G.
-- ------------------------------------------------------------------------------------------------------------
CREATE FUNCTION pg_temp.grn(p_wh text, p_lines jsonb, p_date date DEFAULT NULL, p_key text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_post_goods_receipt(%L::jsonb)',
    jsonb_strip_nulls(jsonb_build_object('tenant_id', '52140214-0000-0000-0000-0000000000a1', 'vendor_id', '52160216-0000-0000-0000-0000000000b1',
                       'warehouse_id', p_wh, 'receipt_date', p_date, 'lines', p_lines, 'idempotency_key', p_key))::text))
$fn$;
-- one delivery line per (product, qty); the invoice line is the product's line of SI1
CREATE FUNCTION pg_temp.dn(p_wh text, p_lines jsonb, p_date date DEFAULT NULL, p_key text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a01', format('public.rpc_post_delivery_note(%L::jsonb)',
    jsonb_build_object('idempotency_key', p_key, 'tenant_id', '52140214-0000-0000-0000-0000000000a1', 'sales_invoice_id', '52160216-0000-0000-0000-0000000005a1',
                       'warehouse_id', p_wh, 'delivery_date', p_date,
                       'lines', (SELECT jsonb_agg(jsonb_build_object('sales_invoice_line_id', l.id, 'qty_entered', (x->>'q')::numeric))
                                 FROM jsonb_array_elements(p_lines) x
                                 JOIN public.sales_invoice_lines l ON l.invoice_id = '52160216-0000-0000-0000-0000000005a1'
                                  AND l.product_id = (x->>'p')::uuid))::text))
$fn$;
-- a DRAFT adjustment on WA's account 1310 (gain 4910, loss 5910); lines (p, w, dq, rate); new_qty = bin quantity + dq
-- (the items trigger derives difference_qty from new_qty - current_qty)
CREATE FUNCTION pg_temp.adj(p_lines jsonb, p_date date DEFAULT NULL) RETURNS uuid LANGUAGE sql AS $fn$
  SELECT (pg_temp.fx('52140214-0000-0000-0000-000000000a06', format('public.rpc_create_stock_adjustment(%L::jsonb)',
    jsonb_build_object('org_id', '52140214-0000-0000-0000-0000000000a1', 'adjustment_type', 'PHYSICAL_COUNT',
                       'reason', 'count', 'adjustment_date', p_date,
                       'inventory_account_id', '52140214-0000-0000-0000-000000001310',
                       'increase_account_id', '52140214-0000-0000-0000-000000004910',
                       'decrease_account_id', '52140214-0000-0000-0000-000000005910',
                       'items', (SELECT jsonb_agg(jsonb_build_object('product_id', x->>'p',
                                   'warehouse_id', COALESCE(x->>'w', '52140214-0000-0000-0000-0000000000f1'),
                                   'current_qty', c.q, 'new_qty', c.q + (x->>'dq')::numeric,
                                   'difference_qty', (x->>'dq')::numeric, 'new_rate', x->>'rate',
                                   'value_difference', 0))
                                 FROM jsonb_array_elements(p_lines) x
                                 CROSS JOIN LATERAL (SELECT COALESCE((SELECT b.actual_qty FROM public.bins b
                                                     WHERE b.product_id = (x->>'p')::uuid
                                                       AND b.warehouse_id = COALESCE(x->>'w', '52140214-0000-0000-0000-0000000000f1')::uuid), 0) AS q) c))::text))->>'adjustment_id')::uuid
$fn$;
CREATE FUNCTION pg_temp.submit(p_adj uuid) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a06', format('public.rpc_submit_stock_adjustment(%L)', p_adj))
$fn$;
CREATE FUNCTION pg_temp.cancel(p_adj uuid) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a06', format('public.rpc_cancel_stock_adjustment(%L, %L)', p_adj, 'wrong count'))
$fn$;
-- the event journals of the old writers are drafts; the history posts them (the cutover refuses drafts on control accounts)
CREATE FUNCTION pg_temp.post_drafts() RETURNS void LANGUAGE sql AS $fn$
  UPDATE public.gl_entries SET status = 'posted'
  WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND status = 'draft'
$fn$;
CREATE FUNCTION pg_temp.report(p_date date DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a08', format('public.rpc_inventory_gl_cutover_report_214(%L, %L::date)',
                    '52140214-0000-0000-0000-0000000000a1', p_date))
$fn$;
CREATE FUNCTION pg_temp.execute(p_date date, p_cls jsonb DEFAULT '[]', p_drift jsonb DEFAULT '[]', p_key text DEFAULT 'cut-216')
RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a05', format(
    'public.rpc_execute_inventory_gl_cutover_214(%L, %L::date, %L::jsonb, %L::jsonb, %L)',
    '52140214-0000-0000-0000-0000000000a1', p_date, p_cls, p_drift, p_key))
$fn$;
CREATE FUNCTION pg_temp.recon(p_date date DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT wardah_internal.inventory_gl_recon_p2_214('52140214-0000-0000-0000-0000000000a1',
                                                    COALESCE(p_date, current_setting('f.l')::date))
$fn$;
CREATE FUNCTION pg_temp.bin_value(p_prod text, p_wh text DEFAULT '52140214-0000-0000-0000-0000000000f1') RETURNS numeric LANGUAGE sql AS $fn$
  SELECT stock_value FROM public.bins WHERE product_id = p_prod::uuid AND warehouse_id = p_wh::uuid
$fn$;
CREATE FUNCTION pg_temp.sum_svd(p_prod text, p_wh text DEFAULT '52140214-0000-0000-0000-0000000000f1') RETURNS numeric LANGUAGE sql AS $fn$
  SELECT COALESCE(sum(stock_value_difference), 0) FROM public.stock_ledger_entries WHERE product_id = p_prod::uuid AND warehouse_id = p_wh::uuid
$fn$;
-- a posted manual journal of the history (owner; draft then posted, through the 184 balance guard)
CREATE FUNCTION pg_temp.je(p_date date, p_dr text, p_cr text, p_amount numeric) RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.gl_entries (id, org_id, entry_number, entry_date, entry_type, status, total_debit, total_credit)
  VALUES (v, '52140214-0000-0000-0000-0000000000a1', 'GL216-' || substr(v::text, 1, 8), p_date, 'manual', 'draft', p_amount, p_amount);
  INSERT INTO public.gl_entry_lines (org_id, tenant_id, entry_id, line_number, account_id, debit, credit)
  SELECT '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-0000000000a1', v, x.n, a.id, x.dr, x.cr
  FROM (VALUES (1, p_dr, p_amount, 0::numeric), (2, p_cr, 0::numeric, p_amount)) x(n, code, dr, cr)
  JOIN public.gl_accounts a ON a.org_id = '52140214-0000-0000-0000-0000000000a1' AND a.code = x.code;
  UPDATE public.gl_entries SET status = 'posted' WHERE id = v;
  RETURN v;
END
$fn$;

-- The history of the 214 fixtures, made consistent: the warehouse account mapping agrees with the warehouses. The
-- opening stock of the 214 fixtures (P1 10.0000, P2 1.0050, voucher 'Opening Stock') was never posted: no replayed
-- source, so the cutover needs its classification (pg_temp.opening_cls: 11.01 against 3200, the remainder -0.0050 a
-- manual_remainder component). Cutover date f.d = the first day of the current local month; the history sits in it
-- (dated today) and every earlier period is closed before a cutover (pg_temp.close_earlier).
ALTER TABLE public.warehouse_gl_mapping DISABLE TRIGGER USER;
INSERT INTO public.warehouse_gl_mapping (warehouse_id, org_id, stock_account) VALUES
  ('52140214-0000-0000-0000-0000000000f1', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001310'),
  ('52140214-0000-0000-0000-0000000000f2', '52140214-0000-0000-0000-0000000000a1', '52140214-0000-0000-0000-000000001320')
ON CONFLICT (warehouse_id) DO UPDATE SET stock_account = EXCLUDED.stock_account;
ALTER TABLE public.warehouse_gl_mapping ENABLE TRIGGER USER;
SELECT set_config('f.d', date_trunc('month', current_setting('f.l')::date)::date::text, false);
CREATE FUNCTION pg_temp.close_earlier() RETURNS void LANGUAGE sql AS $fn$
  UPDATE public.accounting_periods SET status = 'closed'
  WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND start_date < current_setting('f.d')::date AND status = 'open'
$fn$;
CREATE FUNCTION pg_temp.opening_cls() RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT jsonb_build_object('kind', 'manual_movement', 'control_account_id', '52140214-0000-0000-0000-000000001310',
           'account_id', '52140214-0000-0000-0000-000000003200', 'amount', 11.01, 'reason', 'opening stock never posted',
           'sle_ids', (SELECT jsonb_agg(id) FROM public.stock_ledger_entries
                       WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND voucher_type = 'Opening Stock'))
$fn$;

-- ------------------------------------------------------------------------------------------------------------
-- Checks. Every check is recorded and the run ends with one verdict (pg_temp.verdict); a scenario that executes a
-- cutover runs inside a savepoint and keeps its results across the rollback (pg_temp.keep / pg_temp.restore).
-- ------------------------------------------------------------------------------------------------------------
CREATE TEMP TABLE t216_results (n serial, label text, ok boolean, detail text);
CREATE FUNCTION pg_temp.ok(p boolean, p_label text, p_detail text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  INSERT INTO t216_results(label, ok, detail) VALUES (p_label, p IS TRUE, p_detail);
  RAISE NOTICE '% %', CASE WHEN p IS TRUE THEN 'PASS' ELSE 'FAIL' END, p_label;
END
$fn$;
-- the state every refusal must leave untouched
CREATE FUNCTION pg_temp.st() RETURNS text LANGUAGE sql AS $fn$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(concat_ws(',', id, actual_qty, stock_value_difference, stock_value, gl_amount, gl_account_id, entry_seq), ';' ORDER BY id) FROM public.stock_ledger_entries),
    (SELECT string_agg(concat_ws(',', id, actual_qty, stock_value), ';' ORDER BY id) FROM public.bins),
    (SELECT string_agg(concat_ws(',', id, cost_material), ';' ORDER BY id) FROM public.stage_wip_log),
    (SELECT string_agg(concat_ws(',', id, status, total_debit), ';' ORDER BY id) FROM public.gl_entries),
    (SELECT string_agg(concat_ws(',', id, account_id, debit, credit), ';' ORDER BY id) FROM public.gl_entry_lines),
    (SELECT string_agg(concat_ws(',', id, status, canonical_gl_entry_id, canonical_reversal_gl_entry_id, corrects_adjustment_id), ';' ORDER BY id) FROM public.stock_adjustments),
    (SELECT count(*) FROM wardah_internal.inventory_gl_cutover_214),
    (SELECT count(*) FROM wardah_internal.inventory_cutover_runs_216),
    (SELECT count(*) FROM wardah_internal.inventory_cutover_rounding_components_216),
    (SELECT count(*) FROM wardah_internal.inventory_cutover_manual_classifications_216),
    (SELECT count(*) FROM wardah_internal.inventory_doc_postings_216),
    (SELECT count(*) FROM wardah_internal.inventory_gl_openings_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_cutover_classifications_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_system_entries_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_pending_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_rounding_sources_214),
    (SELECT count(*) FROM wardah_internal.inventory_gl_txn_markers_214),
    (SELECT count(*) FROM public.audit_logs)))
$fn$;
-- p_sql must be refused with p_code (message prefix) and leave the state as it was
CREATE FUNCTION pg_temp.refused(p_sql text, p_code text, p_label text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v_msg text; v_detail text; v_before text := pg_temp.st();
BEGIN
  BEGIN
    EXECUTE p_sql;
    RAISE EXCEPTION 'T216_ACCEPTED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_detail = PG_EXCEPTION_DETAIL;
  END;
  IF v_msg = 'T216_ACCEPTED' THEN
    PERFORM pg_temp.ok(false, p_label, 'accepted, expected ' || p_code);
  ELSE
    PERFORM pg_temp.ok(v_msg LIKE p_code || '%' AND pg_temp.st() = v_before, p_label,
                       v_msg || CASE WHEN pg_temp.st() <> v_before THEN ' (STATE CHANGED)' ELSE '' END);
  END IF;
  RETURN v_msg;
END
$fn$;
CREATE FUNCTION pg_temp.verdict(p_name text) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE v_fail text; v_n int; v_f int;
BEGIN
  SELECT count(*), count(*) FILTER (WHERE NOT ok) INTO v_n, v_f FROM t216_results;
  SELECT string_agg(label || COALESCE(' [' || detail || ']', ''), E'\n' ORDER BY n) INTO v_fail FROM t216_results WHERE NOT ok;
  IF v_f > 0 THEN
    RAISE EXCEPTION '%_FAIL (% of % checks): %', p_name, v_f, v_n, E'\n' || v_fail;
  END IF;
  RAISE NOTICE '%: ALL PASS (% checks)', p_name, v_n;
END
$fn$;
-- history written in this transaction is checked as committed history (the deferred 184/214 checks fire in mode none).
-- The history is a past: the old writers date their rows by the document (today by default) and their entries by
-- today, and the cutover refuses any movement or entry dated on or after its date (P1-2, CUTOVER_HISTORY_AFTER_CUTOVER_DATE).
-- So every history row and entry dated in the cutover month is moved to the day before the cutover (f.d - 1), as if
-- written then, before its drafts are posted and the earlier periods closed. Suites that test the date rule itself
-- write their late history after this call.
CREATE FUNCTION pg_temp.history_done() RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  UPDATE public.stock_ledger_entries SET posting_date = current_setting('f.d')::date - 1
  WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND posting_date >= current_setting('f.d')::date;
  -- (the posted-entry guard of the history is set aside for this one fixture statement: the entries are re-dated, not
  -- changed; replica role skips the ordinary triggers of that statement only)
  PERFORM set_config('session_replication_role', 'replica', true);
  UPDATE public.gl_entries SET entry_date = current_setting('f.d')::date - 1
  WHERE org_id = '52140214-0000-0000-0000-0000000000a1' AND entry_date >= current_setting('f.d')::date;
  PERFORM set_config('session_replication_role', 'origin', true);
  PERFORM pg_temp.post_drafts();
  PERFORM pg_temp.close_earlier();
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
END
$fn$;
