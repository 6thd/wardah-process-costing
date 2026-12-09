-- Acceptance for Migration 216 (t10-b), part 2: the cutover execution and its controls (design §4.1, §5; owner
-- approval of 2026-12-09 14:54Z):
--   X  identity, parameters, classification errors: refused with no effect;
--   Y  the GREEN execution, the idempotent replay, the stored report;
--   T  one cutover per transaction (the contract chosen with the owner's recommendation), across organizations and
--      savepoints;
--   F  forgery of the components, injected by a test-only BEFORE INSERT trigger: created_xact forged (alone, with an
--      entry_id change, with an organization leak) is refused by the database (CUTOVER_ROUNDING_COMPONENT_XACT_FORGED), the
--      link check (c), the evidence check (a), the sum check (b) and the alignment check (d), each with a full rollback.
--
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner on a Fresh DB through 216:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_216_cutover.sql
-- Ends with ACCEPTANCE_216_CUTOVER: ALL PASS, or raises ACCEPTANCE_216_CUTOVER_FAIL listing every failed check.
\set ON_ERROR_STOP 1
\set WA '52140214-0000-0000-0000-0000000000f1'
\set P3 '52160216-0000-0000-0000-0000000002f3'
\set ORG '52140214-0000-0000-0000-0000000000a1'
\set H '52160216-0000-0000-0000-0000000000a2'
BEGIN;
\i acceptance_216_fixtures.sql

-- History: the owner's case on P3 (pre-214 writer; drift 0.0001, one alignment row), the fixture's opening stock.
SELECT pg_temp.era('pre_214');
SELECT pg_temp.grn(:'WA', format('[{"product_id":"%s","qty_entered":2,"unit_cost_entered":995.00995}]', :'P3')::jsonb);
SELECT pg_temp.dn(:'WA', format('[{"p":"%s","q":1}]', :'P3')::jsonb);
SELECT pg_temp.era('216');
SELECT pg_temp.history_done();
SELECT jsonb_build_array(pg_temp.opening_cls()) AS cls \gset

-- Organization H, empty and ready (its own gate, periods, WIP mapping; a5 holds its cutover key): the second
-- organization of the one-per-transaction contract and of the organization leak.
INSERT INTO public.organizations (id, name, code, timezone) VALUES (:'H', 'GL216 H', 'GL216-H', 'Asia/Riyadh');
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
VALUES ('52140214-0000-0000-0000-000000000a05', :'H', 'user', true, false);
INSERT INTO public.roles (id, org_id, name, name_ar, is_active) VALUES ('52160216-0000-0000-0000-0000000000c9', :'H', 'GL216 H cut', 'ق', true);
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT '52160216-0000-0000-0000-0000000000c9', id FROM public.permissions WHERE permission_key = 'accounting.inventory_cutover.execute';
INSERT INTO public.user_roles (user_id, role_id, org_id) VALUES ('52140214-0000-0000-0000-000000000a05', '52160216-0000-0000-0000-0000000000c9', :'H');
INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('52160216-0000-0000-0000-000000011340', :'H', '1340', 'WIP H', 'ASSET', 'inventory', 'DEBIT'),
  ('52160216-0000-0000-0000-000000011310', :'H', '1310', 'Inventory H', 'ASSET', 'inventory', 'DEBIT');
INSERT INTO public.gl_event_mappings (org_id, event_code, debit_account_code, credit_account_code) VALUES (:'H', 'MATERIAL_ISSUE', '1340', '1310');
INSERT INTO public.journals (id, org_id, code, name, journal_type, sequence_prefix, is_active)
VALUES ('52160216-0000-0000-0000-0000000000d2', :'H', 'GL216-HJ', 'General H', 'general', 'H216', true) ON CONFLICT DO NOTHING;
INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
SELECT :'H', to_char(d, 'YYYY-MM'), 'P ' || to_char(d, 'YYYY-MM'), 'month', d, (d + interval '1 month' - interval '1 day')::date,
       extract(year FROM d)::int, CASE WHEN d < current_setting('f.d')::date THEN 'closed' ELSE 'open' END
FROM generate_series(current_setting('f.d')::date - interval '2 months', current_setting('f.d')::date + interval '2 months', interval '1 month') g(t),
     LATERAL (SELECT g.t::date AS d) x;
INSERT INTO wardah_internal.inventory_gl_gates_214 (org_id) VALUES (:'H') ON CONFLICT DO NOTHING;
CREATE FUNCTION pg_temp.execute_h(p_key text DEFAULT 'cut-h') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a05', format(
    'public.rpc_execute_inventory_gl_cutover_214(%L, %L::date, ''[]''::jsonb, ''[]''::jsonb, %L)',
    '52160216-0000-0000-0000-0000000000a2', current_setting('f.d'), p_key))
$fn$;
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
SELECT pg_temp.ok((wardah_internal.inventory_cutover_state_216(:'H', current_setting('f.d')::date, '[]', '[]')->>'ready')::boolean
                  AND (wardah_internal.inventory_cutover_state_216(:'ORG', current_setting('f.d')::date, :'cls'::jsonb, '[]')->>'ready')::boolean,
                  'S0 both organizations are ready (G with its opening-stock classification)');

-- ============================================================================================================
-- X: refused with no effect.
-- ============================================================================================================
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a06',
         format('public.rpc_execute_inventory_gl_cutover_214(%L, %L::date, %L::jsonb, ''[]''::jsonb, ''k'')', :'ORG', current_setting('f.d'), :'cls')),
       'PERMISSION_DENIED', 'X1 the org admin without the explicit key is refused');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a05',
         format('public.rpc_execute_inventory_gl_cutover_214(%L, %L::date, %L::jsonb, ''[]''::jsonb, ''k'', 0)', :'ORG', current_setting('f.d'), :'cls')),
       'CUTOVER_LOCK_WAIT_OUT_OF_RANGE', 'X2 lock wait 0 ms');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a05',
         format('public.rpc_execute_inventory_gl_cutover_214(%L, %L::date, %L::jsonb, ''[]''::jsonb, ''k'', 30001)', :'ORG', current_setting('f.d'), :'cls')),
       'CUTOVER_LOCK_WAIT_OUT_OF_RANGE', 'X3 lock wait 30001 ms');
SELECT pg_temp.refused(format('SELECT pg_temp.fx(%L, %L)', '52140214-0000-0000-0000-000000000a05',
         format('public.rpc_execute_inventory_gl_cutover_214(%L, %L::date, %L::jsonb, ''[]''::jsonb, NULL)', :'ORG', current_setting('f.d'), :'cls')),
       'CUTOVER_PARAMETERS_REQUIRED', 'X4 no idempotency key');
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L::date)', current_setting('f.d')), 'CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED',
                       'X5 without the classification of the unposted opening stock');
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L::date, %L::jsonb)', current_setting('f.d'),
                              jsonb_build_array(pg_temp.opening_cls() || '{"amount": 11.005}')), 'CUTOVER_CLASSIFICATION_NOT_HALALA',
                       'X6 a classification below the halala');
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L::date, %L::jsonb)', current_setting('f.d'),
                              jsonb_build_array(pg_temp.opening_cls() || '{"amount": 11.00}')), 'CUTOVER_MANUAL_CLASSIFICATION_AMOUNT_MISMATCH',
                       'X7 a manual classification of another amount than round2 of its rows');
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L::date, %L::jsonb)', current_setting('f.d'),
                              jsonb_build_array(pg_temp.opening_cls() || '{"account_id": "52140214-0000-0000-0000-000000001320"}')),
                       'CUTOVER_CLASSIFICATION_ACCOUNT_FORBIDDEN', 'X8 a classification onto a control account');
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L::date, %L::jsonb)', current_setting('f.d'),
                              jsonb_build_array(pg_temp.opening_cls() || jsonb_build_object('sle_ids', (pg_temp.opening_cls()->'sle_ids') - 0))),
                       'CUTOVER_MANUAL_CLASSIFICATION_SOURCE_MISMATCH', 'X9 a manual classification that names other rows');
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L::date, %L::jsonb, %L::jsonb)', current_setting('f.d'), :'cls',
                              jsonb_build_array(jsonb_build_object('bin_id', (SELECT id FROM public.bins WHERE product_id = :'P3'),
                                'amount', 0.01, 'account_id', '52140214-0000-0000-0000-000000005991', 'reason', 'x'))),
                       'CUTOVER_CLASSIFICATION_INVALID', 'X10 a drift classification of a bin the old writer already explains');
SELECT pg_temp.ok(NOT EXISTS (SELECT 1 FROM public.stock_ledger_entries WHERE voucher_type = 'Inventory Cutover Alignment'),
                  'X11 no refusal left an alignment row');

-- ============================================================================================================
-- F: forgery of the components (test-only BEFORE INSERT trigger; pg_temp.forge_mode says what it does). Every case is
-- refused by name and leaves nothing (pg_temp.refused compares the whole state).
-- ============================================================================================================
SELECT set_config('t216.forge', '', false);
CREATE FUNCTION pg_temp.forge_component() RETURNS trigger LANGUAGE plpgsql AS $fn$
DECLARE v_mode text := current_setting('t216.forge', true);
BEGIN
  IF v_mode LIKE '%xact%' THEN NEW.created_xact := '1'::xid8; END IF;
  IF v_mode LIKE '%entry%' THEN NEW.entry_id := (SELECT id FROM public.gl_entries WHERE org_id = NEW.org_id AND id IS DISTINCT FROM NEW.entry_id LIMIT 1); END IF;
  IF v_mode LIKE '%org%' AND NEW.kind = 'bin_drift' THEN NEW.org_id := '52160216-0000-0000-0000-0000000000a2'; END IF;
  IF v_mode LIKE '%cutover%' THEN NEW.cutover_id := gen_random_uuid(); END IF;
  IF v_mode LIKE '%amount%' AND NEW.kind = 'opening_rounding' AND NEW.amount = -0.0050 THEN NEW.amount := -0.0049; END IF;
  IF v_mode LIKE '%amount%' AND NEW.kind = 'opening_rounding' AND NEW.amount = 0.0001 THEN NEW.amount := 0.0000 + 0.0002 - 0.0002 + 0.0002 - 0.0001 - 0.0001 + 0.0001 - 0.0001 + 0.0001; END IF;
  IF v_mode LIKE '%swap%' AND NEW.kind = 'bin_drift' THEN NEW.source_ref := 'bin:' || gen_random_uuid(); END IF;
  IF v_mode LIKE '%rows%' AND NEW.kind = 'manual_remainder' THEN NEW.sle_ids := NEW.sle_ids[1:1]; END IF;
  IF v_mode LIKE '%drop%' AND NEW.kind = 'bin_drift' THEN RETURN NULL; END IF;
  RETURN NEW;
END
$fn$;
CREATE TRIGGER t216_forge BEFORE INSERT ON wardah_internal.inventory_cutover_rounding_components_216
  FOR EACH ROW EXECUTE FUNCTION pg_temp.forge_component();
CREATE FUNCTION pg_temp.forged(p_mode text, p_code text, p_label text) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  PERFORM set_config('t216.forge', p_mode, false);
  PERFORM pg_temp.refused(format('SELECT pg_temp.execute(%L::date, %L::jsonb)', current_setting('f.d'),
                                 jsonb_build_array(pg_temp.opening_cls())), p_code, p_label);
  PERFORM set_config('t216.forge', '', false);
END
$fn$;
SELECT pg_temp.forged('xact', 'CUTOVER_ROUNDING_COMPONENT_XACT_FORGED', 'F1 created_xact forged: refused by the database row check');
SELECT pg_temp.forged('xact,entry', 'CUTOVER_ROUNDING_COMPONENT_XACT_FORGED', 'F2 created_xact forged together with another entry_id');
SELECT pg_temp.forged('xact,org', 'CUTOVER_ROUNDING_COMPONENT_XACT_FORGED', 'F3 created_xact forged together with an organization leak');
SELECT pg_temp.forged('entry', 'CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH', 'F4 (c) another entry_id');
SELECT pg_temp.forged('org', 'CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH', 'F5 (c) a component written for organization H');
SELECT pg_temp.forged('cutover', 'CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH', 'F6 (c) another cutover_id');
SELECT pg_temp.forged('amount', 'CUTOVER_ROUNDING_COMPONENTS_MISMATCH', 'F7 (a) an amount moved between two components (sum unchanged)');
SELECT pg_temp.forged('swap', 'CUTOVER_ROUNDING_COMPONENTS_MISMATCH', 'F8 (a) a source replaced');
SELECT pg_temp.forged('rows', 'CUTOVER_ROUNDING_COMPONENTS_MISMATCH', 'F9 (a) the rows of a source cut');
SELECT pg_temp.forged('drop', 'CUTOVER_ROUNDING_COMPONENTS_MISMATCH', 'F10 (a) a component dropped');
DROP TRIGGER t216_forge ON wardah_internal.inventory_cutover_rounding_components_216;
-- (b) the rounding line of the entry forged: in G the four components sum to zero, so the entry has no rounding line;
-- the forge adds a balanced pair (5990 debit 0.01, 3200 credit 0.01) after the classification line
CREATE FUNCTION pg_temp.forge_line() RETURNS trigger LANGUAGE plpgsql AS $fn$
BEGIN
  IF NEW.account_id = '52140214-0000-0000-0000-000000003200' AND pg_trigger_depth() = 1 THEN
    INSERT INTO public.gl_entry_lines (org_id, entry_id, line_number, account_id, account_code, debit, credit, debit_amount, credit_amount, description)
    VALUES (NEW.org_id, NEW.entry_id, 900, '52140214-0000-0000-0000-000000005990', '5990', 0.01, 0, 0.01, 0, 'forged'),
           (NEW.org_id, NEW.entry_id, 901, '52140214-0000-0000-0000-000000003200', '3200', 0, 0.01, 0, 0.01, 'forged');
  END IF;
  RETURN NULL;
END
$fn$;
CREATE TRIGGER t216_forge_line AFTER INSERT ON public.gl_entry_lines FOR EACH ROW EXECUTE FUNCTION pg_temp.forge_line();
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L::date, %L::jsonb)', current_setting('f.d'), :'cls'),
                       'CUTOVER_FINAL_CHECK_FAILED', 'F11 (b) the rounding line of the entry is not the sum of the components');
DROP TRIGGER t216_forge_line ON public.gl_entry_lines;
-- (d) the alignment row forged: the bins are no longer the sum of their recorded values
CREATE FUNCTION pg_temp.forge_alignment() RETURNS trigger LANGUAGE plpgsql AS $fn$
BEGIN
  IF NEW.voucher_type = 'Inventory Cutover Alignment' THEN NEW.stock_value_difference := NEW.stock_value_difference + 0.0001; END IF;
  RETURN NEW;
END
$fn$;
CREATE TRIGGER t216_forge_alignment BEFORE INSERT ON public.stock_ledger_entries FOR EACH ROW EXECUTE FUNCTION pg_temp.forge_alignment();
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L::date, %L::jsonb)', current_setting('f.d'), :'cls'),
                       'CUTOVER_FINAL_CHECK_FAILED', 'F12 (d) an alignment row that does not align its bin');
DROP TRIGGER t216_forge_alignment ON public.stock_ledger_entries;
-- the database row check alone (no cutover body): a component row inserted with a forged created_xact is refused
SELECT pg_temp.refused($q$INSERT INTO wardah_internal.inventory_cutover_rounding_components_216 (org_id, cutover_id, entry_id, kind, source_ref, amount, created_xact)
                         VALUES ('52140214-0000-0000-0000-0000000000a1', gen_random_uuid(), NULL, 'opening_rounding', 'bin:x', 0.0001, '1'::xid8)$q$,
                       'CUTOVER_ROUNDING_COMPONENT_XACT_FORGED', 'F13 a direct insert with a forged created_xact is refused by the row check');

-- ============================================================================================================
-- Y: the GREEN execution, then T: one cutover per transaction.
-- ============================================================================================================
SELECT pg_temp.st() AS s_before \gset
SELECT pg_temp.execute(current_setting('f.d')::date, :'cls'::jsonb) AS y1 \gset
SELECT pg_temp.ok((:'y1'::jsonb->>'success')::boolean
                  AND (SELECT count(*) = 1 FROM wardah_internal.inventory_cutover_runs_216 WHERE org_id = :'ORG' AND xact = pg_current_xact_id())
                  AND (SELECT bool_and(created_xact = pg_current_xact_id() AND org_id = :'ORG' AND entry_id = (:'y1'::jsonb->>'entry_id')::uuid)
                       FROM wardah_internal.inventory_cutover_rounding_components_216),
                  'Y1 the cutover executes; its run and every component carry this transaction, this organization and the entry', :'y1');
SELECT pg_temp.refused($q$UPDATE wardah_internal.inventory_cutover_runs_216 SET xact = '1'::xid8$q$, 'INVENTORY_GL_HISTORY_APPEND_ONLY',
                       'F14 the runs table is append-only (UPDATE refused)');
SELECT pg_temp.refused($q$UPDATE wardah_internal.inventory_cutover_rounding_components_216 SET amount = 0$q$, 'INVENTORY_GL_HISTORY_APPEND_ONLY',
                       'F15 the components table is append-only (UPDATE refused)');
SELECT pg_temp.refused($q$DELETE FROM wardah_internal.inventory_cutover_rounding_components_216$q$, 'INVENTORY_GL_HISTORY_APPEND_ONLY',
                       'F16 the components table is append-only (DELETE refused)');
SELECT pg_temp.execute(current_setting('f.d')::date, :'cls'::jsonb) AS y2 \gset
SELECT pg_temp.ok((:'y2'::jsonb->>'idempotent_replay')::boolean AND (:'y2'::jsonb - 'idempotent_replay') = :'y1'::jsonb,
                  'Y2 the same key replays the stored result, nothing written');
SELECT pg_temp.refused(format('SELECT pg_temp.execute(%L::date, %L::jsonb, ''[]''::jsonb, ''another'')', current_setting('f.d'), :'cls'),
                       'CUTOVER_ALREADY_EXECUTED', 'Y3 another key is refused');
SELECT pg_temp.report(current_setting('f.d')::date) AS y4 \gset
SELECT pg_temp.ok(NOT (:'y4'::jsonb->>'ready')::boolean AND (:'y4'::jsonb->'blocking') ? 'CUTOVER_ALREADY_EXECUTED'
                  AND :'y4'::jsonb->>'report_basis' = 'stored_at_execution',
                  'Y4 the report after the execution is the stored report, CUTOVER_ALREADY_EXECUTED');
SELECT pg_temp.refused('SELECT pg_temp.execute_h()', 'CUTOVER_ONE_PER_TRANSACTION',
                       'T1 a second organization''s cutover in the same transaction is refused');
SAVEPOINT t2;
SELECT pg_temp.refused('SELECT pg_temp.execute_h()', 'CUTOVER_ONE_PER_TRANSACTION',
                       'T2 a savepoint is the same transaction: still refused');
ROLLBACK TO SAVEPOINT t2;
SELECT pg_temp.ok((SELECT count(*) = 0 FROM wardah_internal.inventory_cutover_runs_216 WHERE org_id = :'H')
                  AND (SELECT count(*) = 0 FROM wardah_internal.inventory_cutover_rounding_components_216 WHERE org_id = :'H'),
                  'T3 nothing of H was written');
SELECT json_agg(t)::text AS keep FROM t216_results t \gset
ROLLBACK;
BEGIN;
\i acceptance_216_fixtures.sql
INSERT INTO t216_results SELECT * FROM json_populate_recordset(NULL::t216_results, :'keep'::json);
-- T4 H alone in its own transaction executes (empty organization: no entry, no component)
INSERT INTO public.organizations (id, name, code, timezone) VALUES (:'H', 'GL216 H', 'GL216-H', 'Asia/Riyadh');
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
VALUES ('52140214-0000-0000-0000-000000000a05', :'H', 'user', true, false);
INSERT INTO public.roles (id, org_id, name, name_ar, is_active) VALUES ('52160216-0000-0000-0000-0000000000c9', :'H', 'GL216 H cut', 'ق', true);
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT '52160216-0000-0000-0000-0000000000c9', id FROM public.permissions WHERE permission_key = 'accounting.inventory_cutover.execute';
INSERT INTO public.user_roles (user_id, role_id, org_id) VALUES ('52140214-0000-0000-0000-000000000a05', '52160216-0000-0000-0000-0000000000c9', :'H');
INSERT INTO public.gl_accounts (id, org_id, code, name, category, subtype, normal_balance) VALUES
  ('52160216-0000-0000-0000-000000011340', :'H', '1340', 'WIP H', 'ASSET', 'inventory', 'DEBIT'),
  ('52160216-0000-0000-0000-000000011310', :'H', '1310', 'Inventory H', 'ASSET', 'inventory', 'DEBIT');
INSERT INTO public.gl_event_mappings (org_id, event_code, debit_account_code, credit_account_code) VALUES (:'H', 'MATERIAL_ISSUE', '1340', '1310');
INSERT INTO public.journals (id, org_id, code, name, journal_type, sequence_prefix, is_active)
VALUES ('52160216-0000-0000-0000-0000000000d2', :'H', 'GL216-HJ', 'General H', 'general', 'H216', true) ON CONFLICT DO NOTHING;
INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
SELECT :'H', to_char(d, 'YYYY-MM'), 'P ' || to_char(d, 'YYYY-MM'), 'month', d, (d + interval '1 month' - interval '1 day')::date,
       extract(year FROM d)::int, CASE WHEN d < current_setting('f.d')::date THEN 'closed' ELSE 'open' END
FROM generate_series(current_setting('f.d')::date - interval '2 months', current_setting('f.d')::date + interval '2 months', interval '1 month') g(t),
     LATERAL (SELECT g.t::date AS d) x;
INSERT INTO wardah_internal.inventory_gl_gates_214 (org_id) VALUES (:'H') ON CONFLICT DO NOTHING;
SELECT pg_temp.fx('52140214-0000-0000-0000-000000000a05', format(
  'public.rpc_execute_inventory_gl_cutover_214(%L, %L::date, ''[]''::jsonb, ''[]''::jsonb, %L)', :'H', current_setting('f.d'), 'cut-h')) AS t4 \gset
SELECT pg_temp.ok((:'t4'::jsonb->>'success')::boolean AND :'t4'::jsonb->>'entry_id' IS NULL
                  AND (SELECT count(*) = 0 FROM wardah_internal.inventory_cutover_rounding_components_216 WHERE org_id = :'H'),
                  'T4 H in its own transaction executes (no entry, no component: nothing to round)', :'t4');

SELECT pg_temp.verdict('ACCEPTANCE_216_CUTOVER');
ROLLBACK;
