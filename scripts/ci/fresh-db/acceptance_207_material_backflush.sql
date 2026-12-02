-- Acceptance for Migration 207 on a fresh database through 207 (owner decision group C, 2026-11-30;
-- design docs/db/MATERIAL_BACKFLUSH_207_DESIGN.md).
--
-- Proves, through the public RPCs as authenticated (fixtures and storage checks as the table owner):
--   1. catalog: private storage, RPC grants, internals closed, no seeded policy or variance reason (X3, C7);
--   2. X3: with no issue policy, approving a production quantity succeeds and moves no stock;
--   3. DX3 (design §5) step by step: manual issue, approvals with good + spoiled (C2), cumulative settlement
--      (C3), a correction DOWN (X2: the replaced version's backflush reversed at its own value, the
--      difference issued), its replay by the same key and a repeated approval (no new movement, balances
--      unchanged), an extra manual issue, a return at the ORIGINAL cost after the average moved (C6), a
--      further record, and a correction UP;
--   4. X5: a record whose first component has stock and whose second does not: the approval fails, the record
--      stays submitted, and both components' bins, ledger rows and the WIP cost are unchanged; posted
--      consumption outside the issue ledger blocks the automatic issue of its stage (Codex P1);
--   5. C5: a substitute without an approved link is a surplus of its own; with a link its factor converts it;
--   6. C3 explicit allocation, released when its record is rejected or withdrawn (Codex P2);
--   7. C7: an unclassified variance is reported to the 208 gate; the empty reason list blocks classification;
--      a classification clears it until the next movement;
--   8. history is append-only.
-- Rolled back at the end.
\set ON_ERROR_STOP on

BEGIN;

-- ---------------------------------------------------------------------
-- 1. Catalog.
-- ---------------------------------------------------------------------
DO $catalog$
DECLARE
  v_t text;
  v_fn text;
BEGIN
  FOREACH v_t IN ARRAY ARRAY['wardah_internal.mfg_issue_policies_207', 'wardah_internal.mfg_issue_policy_items_207',
    'wardah_internal.mfg_issue_policy_audit_207', 'wardah_internal.mfg_issue_keys_207',
    'wardah_internal.mfg_record_corrections_207', 'wardah_internal.mfg_material_substitutes_207',
    'wardah_internal.mfg_issue_movements_207', 'wardah_internal.mfg_issue_allocations_207',
    'wardah_internal.mfg_issue_allocation_releases_207', 'wardah_internal.mfg_issue_variance_reasons_207', 'wardah_internal.mfg_issue_variance_classifications_207',
    'wardah_internal.mfg_backflush_results_207'] LOOP
    IF has_table_privilege('authenticated', v_t, 'SELECT') OR has_table_privilege('authenticated', v_t, 'INSERT')
       OR has_table_privilege('anon', v_t, 'SELECT') OR has_table_privilege('service_role', v_t, 'SELECT') THEN
      RAISE EXCEPTION 'PR207_TABLE_EXPOSED: %', v_t;
    END IF;
  END LOOP;
  FOREACH v_fn IN ARRAY ARRAY[
    'public.rpc_set_mfg_issue_policy_207(uuid,text,text,uuid,jsonb,text)',
    'public.rpc_correct_production_record_207(uuid,uuid,numeric,numeric,text,uuid)',
    'public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)',
    'public.rpc_allocate_material_issue_207(uuid,uuid,uuid,numeric,uuid)',
    'public.rpc_set_material_substitute_207(uuid,uuid,uuid,numeric,timestamp with time zone,boolean,text,uuid)',
    'public.rpc_add_issue_variance_reason_207(uuid,text,text,text)',
    'public.rpc_classify_issue_variance_207(uuid,uuid,uuid,uuid,uuid,text,uuid)',
    'public.rpc_get_mo_material_issue_207(uuid,uuid)',
    'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'] LOOP
    IF NOT has_function_privilege('authenticated', v_fn, 'EXECUTE') OR has_function_privilege('anon', v_fn, 'EXECUTE')
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_fn::regprocedure) THEN
      RAISE EXCEPTION 'PR207_RPC_ACL_UNEXPECTED: %', v_fn;
    END IF;
  END LOOP;
  IF has_function_privilege('authenticated', 'wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'wardah_internal.mfg_issue_unclassified_count_207(uuid,uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'PR207_INTERNAL_EXPOSED';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_variance_reasons_207)
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_policies_207) THEN
    RAISE EXCEPTION 'PR207_SEEDED';
  END IF;
  RAISE NOTICE 'PR207_CATALOG_OK';
END
$catalog$;

-- ---------------------------------------------------------------------
-- Fixtures (as owner).
-- ---------------------------------------------------------------------
INSERT INTO public.organizations (id, name, code, timezone) VALUES
  ('52070207-0000-0000-0000-0000000000a1', 'PR207 A', 'PR207-A', 'Asia/Riyadh');
CREATE TEMP TABLE pr_users (k text PRIMARY KEY, id uuid);
INSERT INTO pr_users VALUES
  ('planner',    '52070207-0000-0000-0000-000000000a01'),  -- snapshots create
  ('snapappr',   '52070207-0000-0000-0000-000000000a02'),  -- snapshots approve
  ('recorder',   '52070207-0000-0000-0000-000000000a03'),  -- production_records.record
  ('approver',   '52070207-0000-0000-0000-000000000a04'),  -- production_records.approve + approve_late
  ('issuer',     '52070207-0000-0000-0000-000000000a05'),  -- material_consumption.consume + issue.return + issue.allocate
  ('settings',   '52070207-0000-0000-0000-000000000a06'),  -- settings.update + material_substitutes.approve
  ('classifier', '52070207-0000-0000-0000-000000000a07'),  -- material_variances.classify
  ('member',     '52070207-0000-0000-0000-000000000a08'),   -- plain member
  ('admin',      '52070207-0000-0000-0000-000000000a09');  -- org admin, no role (has_permission bypass)
GRANT SELECT ON pr_users TO authenticated;
INSERT INTO auth.users (id, email) SELECT id, k || '@pr207.example.test' FROM pr_users;
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT id, '52070207-0000-0000-0000-0000000000a1', CASE WHEN k = 'admin' THEN 'admin' ELSE 'user' END, true, k = 'admin' FROM pr_users;
INSERT INTO public.roles (id, org_id, name, name_ar, is_active)
SELECT ('52070207-0000-0000-0000-0000000000c' || n)::uuid, '52070207-0000-0000-0000-0000000000a1', 'PR207 r' || n, 'د' || n, true
FROM generate_series(1, 7) n;
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52070207-0000-0000-0000-0000000000c1', 'manufacturing.bom_snapshots.create'),
  ('52070207-0000-0000-0000-0000000000c2', 'manufacturing.bom_snapshots.approve'),
  ('52070207-0000-0000-0000-0000000000c3', 'manufacturing.production_records.record'),
  ('52070207-0000-0000-0000-0000000000c4', 'manufacturing.production_records.approve'),
  ('52070207-0000-0000-0000-0000000000c4', 'manufacturing.production_records.approve_late'),
  ('52070207-0000-0000-0000-0000000000c5', 'manufacturing.material_consumption.consume'),
  ('52070207-0000-0000-0000-0000000000c5', 'manufacturing.material_issue.return'),
  ('52070207-0000-0000-0000-0000000000c5', 'manufacturing.material_issue.allocate'),
  ('52070207-0000-0000-0000-0000000000c6', 'manufacturing.settings.update'),
  ('52070207-0000-0000-0000-0000000000c6', 'manufacturing.material_substitutes.approve'),
  -- Role c7 starts with no key: ج7 leaves the classifying authority open; section 7 grants it later.
  ('52070207-0000-0000-0000-0000000000c6', 'manufacturing.settings.read')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id)
SELECT u.id, r.role_id::uuid, '52070207-0000-0000-0000-0000000000a1' FROM (VALUES
  ('planner', '52070207-0000-0000-0000-0000000000c1'), ('snapappr', '52070207-0000-0000-0000-0000000000c2'),
  ('recorder', '52070207-0000-0000-0000-0000000000c3'), ('approver', '52070207-0000-0000-0000-0000000000c4'),
  ('issuer', '52070207-0000-0000-0000-0000000000c5'), ('settings', '52070207-0000-0000-0000-0000000000c6'),
  ('classifier', '52070207-0000-0000-0000-0000000000c7')
) r(k, role_id) JOIN pr_users u ON u.k = r.k;

INSERT INTO public.work_centers (id, org_id, code, name, is_active) VALUES
  ('52070207-0000-0000-0000-0000000000d1', '52070207-0000-0000-0000-0000000000a1', 'WC-EXT', 'Extrusion', true);
INSERT INTO public.manufacturing_stages (id, org_id, code, name, order_sequence, work_center_id, is_active) VALUES
  ('52070207-0000-0000-0000-0000000000e1', '52070207-0000-0000-0000-0000000000a1', 'ST-1', 'Extrusion', 10, '52070207-0000-0000-0000-0000000000d1', true),
  ('52070207-0000-0000-0000-0000000000e2', '52070207-0000-0000-0000-0000000000a1', 'ST-2', 'Laminate', 20, '52070207-0000-0000-0000-0000000000d1', true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES
  ('52070207-0000-0000-0000-0000000000f1', '52070207-0000-0000-0000-0000000000a1', 'PR207-WH', 'Raw materials');
INSERT INTO wardah_internal.mfg_cost_policy_versions
  (org_id, version_no, effective_from, labor_cost_source, default_labor_rate_per_hour, pin_event, idempotency_key, payload_hash)
VALUES ('52070207-0000-0000-0000-0000000000a1', 1,
        wardah_internal.mfg_cost_policy_org_today_204('52070207-0000-0000-0000-0000000000a1', true) - 60,
        'work_center_rate', 30, 'mo_created', gen_random_uuid(), 'pr207');
UPDATE wardah_internal.material_issue_wo_policies
   SET allowed_statuses = ARRAY['IN_PROGRESS']
 WHERE org_id = '52070207-0000-0000-0000-0000000000a1';

-- Materials (item id = product id): FILM, P1 < P2 (uuid order: P1 is issued first), SUB; finished goods.
INSERT INTO public.items (id, org_id, code, name) VALUES
  ('52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000000a1', 'FILM', 'Film'),
  ('52070207-0000-0000-0000-0000000002a1', '52070207-0000-0000-0000-0000000000a1', 'P1', 'Part 1'),
  ('52070207-0000-0000-0000-0000000002b1', '52070207-0000-0000-0000-0000000000a1', 'P2', 'Part 2'),
  ('52070207-0000-0000-0000-0000000002c1', '52070207-0000-0000-0000-0000000000a1', 'SUB', 'Substitute film'),
  ('52070207-0000-0000-0000-0000000001a1', '52070207-0000-0000-0000-0000000000a1', 'FG-A', 'Bag A'),
  ('52070207-0000-0000-0000-0000000001b1', '52070207-0000-0000-0000-0000000000a1', 'FG-B', 'Kit B'),
  ('52070207-0000-0000-0000-0000000001c1', '52070207-0000-0000-0000-0000000000a1', 'FG-E', 'Laminated bag (film in two stages)'),
  ('52070207-0000-0000-0000-0000000001d1', '52070207-0000-0000-0000-0000000000a1', 'FG-D', 'Bag with film twice in one stage');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT i.id, i.org_id, i.code, i.name, (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true
FROM public.items i WHERE i.org_id = '52070207-0000-0000-0000-0000000000a1' AND i.code IN ('FILM','P1','P2','SUB');

INSERT INTO public.bom_headers (id, org_id, bom_number, item_id, quantity, bom_version, effective_date, status, is_active) VALUES
  ('52070207-0000-0000-0000-0000000001aa', '52070207-0000-0000-0000-0000000000a1', 'BOM-A', '52070207-0000-0000-0000-0000000001a1', 1, 1, '2026-01-01', 'APPROVED', true),
  ('52070207-0000-0000-0000-0000000001bb', '52070207-0000-0000-0000-0000000000a1', 'BOM-B', '52070207-0000-0000-0000-0000000001b1', 1, 1, '2026-01-01', 'APPROVED', true),
  ('52070207-0000-0000-0000-0000000001cc', '52070207-0000-0000-0000-0000000000a1', 'BOM-E', '52070207-0000-0000-0000-0000000001c1', 1, 1, '2026-01-01', 'APPROVED', true),
  ('52070207-0000-0000-0000-0000000001dd', '52070207-0000-0000-0000-0000000000a1', 'BOM-DUP', '52070207-0000-0000-0000-0000000001d1', 1, 1, '2026-01-01', 'APPROVED', true);
INSERT INTO public.bom_operations (org_id, bom_id, operation_sequence, operation_code, operation_name, work_center_id) VALUES
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001aa', 10, 'EXT', 'Extrude', '52070207-0000-0000-0000-0000000000d1'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001bb', 10, 'EXT', 'Extrude', '52070207-0000-0000-0000-0000000000d1'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001cc', 10, 'EXT', 'Extrude', '52070207-0000-0000-0000-0000000000d1'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001cc', 20, 'LAM', 'Laminate', '52070207-0000-0000-0000-0000000000d1'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001dd', 10, 'EXT', 'Extrude', '52070207-0000-0000-0000-0000000000d1');
ALTER TABLE public.bom_lines DISABLE TRIGGER USER;
INSERT INTO public.bom_lines (org_id, bom_id, sequence, item_id, product_id, quantity, quantity_base, scrap_factor, yield_percentage, operation_sequence, line_type) VALUES
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001aa', 1, '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 0.05, 0.05, 0, 100, 10, 'COMPONENT'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001bb', 1, '52070207-0000-0000-0000-0000000002a1', '52070207-0000-0000-0000-0000000002a1', 1, 1, 0, 100, 10, 'COMPONENT'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001bb', 2, '52070207-0000-0000-0000-0000000002b1', '52070207-0000-0000-0000-0000000002b1', 1, 1, 0, 100, 10, 'COMPONENT'),
  -- BOM-E: the same film in two stages (two keys). BOM-DUP: the same film twice in one stage (refused).
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001cc', 1, '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 0.05, 0.05, 0, 100, 10, 'COMPONENT'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001cc', 2, '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 0.02, 0.02, 0, 100, 20, 'COMPONENT'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001dd', 1, '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 0.05, 0.05, 0, 100, 10, 'COMPONENT'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000001dd', 2, '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 0.01, 0.01, 0, 100, 10, 'COMPONENT');
ALTER TABLE public.bom_lines ENABLE TRIGGER USER;

-- Orders: A = DX3, B = shortage, C = substitute, D = explicit allocation, X = no policy (all on BOM-A except B).
INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, quantity, status) VALUES
  ('52070207-0000-0000-0000-0000000003a1', '52070207-0000-0000-0000-0000000000a1', 'PR207-A', '52070207-0000-0000-0000-0000000001a1', 2000, 'in_progress'),
  ('52070207-0000-0000-0000-0000000003b1', '52070207-0000-0000-0000-0000000000a1', 'PR207-B', '52070207-0000-0000-0000-0000000001b1', 10, 'in_progress'),
  ('52070207-0000-0000-0000-0000000003c1', '52070207-0000-0000-0000-0000000000a1', 'PR207-C', '52070207-0000-0000-0000-0000000001a1', 1000, 'in_progress'),
  ('52070207-0000-0000-0000-0000000003d1', '52070207-0000-0000-0000-0000000000a1', 'PR207-D', '52070207-0000-0000-0000-0000000001a1', 1000, 'in_progress'),
  ('52070207-0000-0000-0000-0000000003e1', '52070207-0000-0000-0000-0000000000a1', 'PR207-X', '52070207-0000-0000-0000-0000000001a1', 1000, 'in_progress'),
  ('52070207-0000-0000-0000-0000000003f1', '52070207-0000-0000-0000-0000000000a1', 'PR207-F', '52070207-0000-0000-0000-0000000001c1', 1000, 'in_progress'),
  ('52070207-0000-0000-0000-000000000301', '52070207-0000-0000-0000-0000000000a1', 'PR207-0', '52070207-0000-0000-0000-0000000001d1', 100, 'in_progress');
ALTER TABLE wardah_internal.mo_cost_policy_pins DISABLE TRIGGER USER;
UPDATE wardah_internal.mo_cost_policy_pins
SET pinned_on = (date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh') - interval '2 months')::date + 1
WHERE org_id = '52070207-0000-0000-0000-0000000000a1';
ALTER TABLE wardah_internal.mo_cost_policy_pins ENABLE TRIGGER USER;
ALTER TABLE public.work_orders DISABLE TRIGGER USER;
INSERT INTO public.work_orders (id, org_id, mo_id, work_center_id, work_order_number, operation_sequence, operation_name, planned_quantity, status)
SELECT ('52070207-0000-0000-0000-0000000004' || substr(m.id::text, 35, 2))::uuid, m.org_id, m.id, '52070207-0000-0000-0000-0000000000d1',
       m.order_number || '-WO10', 10, 'Extrude', m.quantity, 'IN_PROGRESS'
FROM public.manufacturing_orders m WHERE m.org_id = '52070207-0000-0000-0000-0000000000a1';
INSERT INTO public.work_orders (id, org_id, mo_id, work_center_id, work_order_number, operation_sequence, operation_name, planned_quantity, status)
VALUES ('52070207-0000-0000-0000-0000000004f2', '52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003f1',
        '52070207-0000-0000-0000-0000000000d1', 'PR207-F-WO20', 20, 'Laminate', 1000, 'IN_PROGRESS');
ALTER TABLE public.work_orders ENABLE TRIGGER USER;
INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end)
SELECT m.org_id, m.id, '52070207-0000-0000-0000-0000000000e1'::uuid, CURRENT_DATE - 1, CURRENT_DATE + 1
FROM public.manufacturing_orders m WHERE m.org_id = '52070207-0000-0000-0000-0000000000a1'
UNION ALL SELECT '52070207-0000-0000-0000-0000000000a1'::uuid, '52070207-0000-0000-0000-0000000003f1'::uuid, '52070207-0000-0000-0000-0000000000e2'::uuid, CURRENT_DATE - 1, CURRENT_DATE + 1;
INSERT INTO public.material_reservations (org_id, mo_id, item_id, product_id, quantity_reserved, status) VALUES
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003a1', '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 200, 'reserved'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003b1', '52070207-0000-0000-0000-0000000002a1', '52070207-0000-0000-0000-0000000002a1', 10, 'reserved'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003b1', '52070207-0000-0000-0000-0000000002b1', '52070207-0000-0000-0000-0000000002b1', 10, 'reserved'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003c1', '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 100, 'reserved'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003c1', '52070207-0000-0000-0000-0000000002c1', '52070207-0000-0000-0000-0000000002c1', 100, 'reserved'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003d1', '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 100, 'reserved'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003e1', '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 100, 'reserved'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003f1', '52070207-0000-0000-0000-0000000002f1', '52070207-0000-0000-0000-0000000002f1', 100, 'reserved'),
  ('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000003f1', '52070207-0000-0000-0000-0000000002c1', '52070207-0000-0000-0000-0000000002c1', 20, 'reserved');
-- Opening stock (owner): FILM 1000 at 2.00, P1 100 at 1.00, P2 only 1 at 1.00, SUB 120 at 3.00 (100 reserved by C, 20 by F).
SELECT public.wardah_apply_stock_incoming('52070207-0000-0000-0000-0000000000a1', p.id, '52070207-0000-0000-0000-0000000000f1',
       p.q, p.r, 'Opening Stock', gen_random_uuid(), 'PR207-OPEN', CURRENT_DATE, NULL)
FROM (VALUES ('52070207-0000-0000-0000-0000000002f1'::uuid, 1000::numeric, 2::numeric),
             ('52070207-0000-0000-0000-0000000002a1'::uuid, 100, 1), ('52070207-0000-0000-0000-0000000002b1'::uuid, 1, 1),
             ('52070207-0000-0000-0000-0000000002c1'::uuid, 120, 3)) p(id, q, r);

CREATE TEMP TABLE pr_ids (k text PRIMARY KEY, id uuid);
GRANT SELECT, INSERT, UPDATE ON pr_ids TO authenticated;
SELECT set_config('pr.cal', (date_trunc('month', now() AT TIME ZONE 'Asia/Riyadh') - interval '2 months')::date::text, false);

-- Runs p_call as p_user and requires p_expected ('OK' or a code in the error). A refused call leaves no trace.
CREATE FUNCTION pg_temp.pr(p_user text, p_label text, p_call text, p_expected text DEFAULT 'OK') RETURNS jsonb
LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text; v_res jsonb;
BEGIN
  SELECT COALESCE((SELECT id::text FROM pr_users WHERE k = p_user), '') INTO v_uid;
  PERFORM set_config('request.jwt.claim.sub', v_uid, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', NULLIF(v_uid, ''), 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::jsonb' INTO v_res;
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  IF (p_expected = 'OK' AND v_got <> 'OK') OR position(p_expected IN v_got) = 0 THEN
    RAISE EXCEPTION 'PR207_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
  RETURN v_res;
END
$fn$;
CREATE FUNCTION pg_temp.id(p_k text) RETURNS uuid LANGUAGE sql AS $fn$ SELECT id FROM pr_ids WHERE k = p_k $fn$;
CREATE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'PR207_VALUE_MISMATCH [%]: got % want %', p_label, p_got, p_want;
  END IF;
END
$fn$;
CREATE FUNCTION pg_temp.mo(p_k text) RETURNS uuid LANGUAGE sql AS $fn$
  SELECT ('52070207-0000-0000-0000-0000000003' || p_k || '1')::uuid $fn$;
CREATE FUNCTION pg_temp.wo(p_k text) RETURNS uuid LANGUAGE sql AS $fn$
  SELECT ('52070207-0000-0000-0000-0000000004' || p_k || '1')::uuid $fn$;
-- Net consumption and expected of FILM (or a product) on an order's stage.
CREATE FUNCTION pg_temp.net(p_mo text, p_product uuid DEFAULT '52070207-0000-0000-0000-0000000002f1') RETURNS numeric
LANGUAGE sql AS $fn$
  SELECT round(COALESCE(wardah_internal.mfg_issue_net_207(
    wardah_internal.mfg_issue_key_id_207(pg_temp.mo(p_mo), '52070207-0000-0000-0000-0000000000e1', p_product)), 0), 6) $fn$;
CREATE FUNCTION pg_temp.expected(p_mo text, p_product uuid DEFAULT '52070207-0000-0000-0000-0000000002f1') RETURNS numeric
LANGUAGE sql AS $fn$
  SELECT round(wardah_internal.mfg_issue_expected_207(pg_temp.mo(p_mo), '52070207-0000-0000-0000-0000000000e1', p_product), 6) $fn$;
CREATE FUNCTION pg_temp.bin(p_product uuid) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT actual_qty FROM public.bins WHERE product_id = p_product AND warehouse_id = '52070207-0000-0000-0000-0000000000f1' $fn$;
CREATE FUNCTION pg_temp.sle() RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM public.stock_ledger_entries WHERE org_id = '52070207-0000-0000-0000-0000000000a1' $fn$;
CREATE FUNCTION pg_temp.wip(p_mo text) RETURNS numeric LANGUAGE sql AS $fn$
  SELECT cost_material FROM public.stage_wip_log WHERE mo_id = pg_temp.mo(p_mo) $fn$;

-- Record as recorder, submit, and (unless p_approve is false) approve as approver. Stores the id as p_k.
CREATE FUNCTION pg_temp.record(p_k text, p_mo text, p_good numeric, p_spoiled numeric, p_minutes_ago integer,
                               p_approve boolean DEFAULT true, p_expect text DEFAULT 'OK') RETURNS jsonb
LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.pr('recorder', p_k || ' record', format(
    'public.rpc_record_production_206(%L, %L, 10, %L, %s, %s, now() - interval ''%s minutes'', now() - interval ''%s minutes'', %L, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo(p_mo), pg_temp.wo(p_mo), p_good, p_spoiled, p_minutes_ago, p_minutes_ago - 1, p_k));
  INSERT INTO pr_ids VALUES (p_k, (v->>'id')::uuid);
  PERFORM pg_temp.pr('recorder', p_k || ' submit', format(
    'public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)', '52070207-0000-0000-0000-0000000000a1', v->>'id'));
  IF p_approve THEN
    RETURN pg_temp.approve(p_k, p_expect);
  END IF;
  RETURN v;
END
$fn$;
CREATE FUNCTION pg_temp.approve(p_k text, p_expect text DEFAULT 'OK') RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT pg_temp.pr('approver', p_k || ' approve', format(
    'public.rpc_transition_production_entry_206(%L, ''record'', %L, ''approve'', ''shift sheet'')',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id(p_k)), p_expect) $fn$;
-- A manual issue through M192 as issuer. Stores the material_consumption id as p_k.
CREATE FUNCTION pg_temp.manual(p_k text, p_mo text, p_product uuid, p_qty numeric) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v jsonb;
BEGIN
  v := pg_temp.pr('issuer', p_k || ' manual issue', format(
    'public.rpc_consume_material_event(%L, %L, gen_random_uuid(), jsonb_build_array(jsonb_build_object(''item_id'', %L, ''reservation_id'', %L, ''warehouse_id'', %L, ''work_order_id'', %L, ''uom_id'', %L, ''quantity'', %s, ''consumption_type'', ''MANUAL'')))',
    pg_temp.mo(p_mo), '52070207-0000-0000-0000-0000000000e1', p_product,
    (SELECT id FROM public.material_reservations WHERE mo_id = pg_temp.mo(p_mo) AND product_id = p_product),
    '52070207-0000-0000-0000-0000000000f1', pg_temp.wo(p_mo), (SELECT base_uom_id FROM public.products WHERE id = p_product), p_qty));
  INSERT INTO pr_ids VALUES (p_k, (v->'consumption_ids'->>0)::uuid);
  RETURN v;
END
$fn$;

-- Calendar and snapshots.
SELECT pg_temp.pr('settings', 'calendar', format('public.rpc_add_mfg_period_calendar_206(%L, %L, ''pr207'')',
  '52070207-0000-0000-0000-0000000000a1', current_setting('pr.cal')));
DO $snap$
DECLARE v_mo text; v jsonb;
BEGIN
  FOREACH v_mo IN ARRAY ARRAY['a','b','c','d','e','f'] LOOP
    v := pg_temp.pr('planner', 'snapshot ' || v_mo, format('public.rpc_create_mo_bom_snapshot_206(%L, %L, NULL, NULL, NULL, gen_random_uuid())',
      '52070207-0000-0000-0000-0000000000a1', pg_temp.mo(v_mo)));
    PERFORM pg_temp.pr('snapappr', 'approve snapshot ' || v_mo, format('public.rpc_approve_mo_bom_snapshot_206(%L, %L)',
      '52070207-0000-0000-0000-0000000000a1', v->>'id'));
  END LOOP;
END
$snap$;

-- ---------------------------------------------------------------------
-- 2. X3: no issue policy -> approval succeeds and moves no stock.
-- ---------------------------------------------------------------------
DO $x3$
DECLARE v_sle bigint := pg_temp.sle(); v_bin numeric := pg_temp.bin('52070207-0000-0000-0000-0000000002f1'); v jsonb;
BEGIN
  v := pg_temp.record('RX', 'e', 100, 0, 30);
  IF v->>'status' <> 'approved' OR v->'backflush'->>'mode' <> 'manual' OR (v->'backflush'->>'stock_movements')::int <> 0 THEN
    RAISE EXCEPTION 'PR207_X3_RESULT: %', v;
  END IF;
  PERFORM pg_temp.eq('X3 ledger rows unchanged', pg_temp.sle(), v_sle);
  PERFORM pg_temp.eq('X3 bin unchanged', pg_temp.bin('52070207-0000-0000-0000-0000000002f1'), v_bin);
  PERFORM pg_temp.eq('X3 no movements', (SELECT count(*) FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = pg_temp.mo('e')), 0);
  PERFORM pg_temp.eq('X3 expected still visible', pg_temp.expected('e'), 5);
  RAISE NOTICE 'PR207_X3_DEFAULT_MANUAL_OK';
END
$x3$;

-- Policy: backflush by default, cumulative, raw-material warehouse.
SELECT pg_temp.pr('issuer', 'policy needs settings permission', format(
  'public.rpc_set_mfg_issue_policy_207(%L, ''backflush'', ''cumulative'', %L, NULL, ''go'')',
  '52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000000f1'), 'MFG_ISSUE_PERMISSION_DENIED');
SELECT pg_temp.pr('settings', 'backflush needs a warehouse', format(
  'public.rpc_set_mfg_issue_policy_207(%L, ''backflush'', ''cumulative'', NULL, NULL, ''go'')',
  '52070207-0000-0000-0000-0000000000a1'), 'MFG_BACKFLUSH_WAREHOUSE_REQUIRED');
SELECT pg_temp.pr('settings', 'policy set', format(
  'public.rpc_set_mfg_issue_policy_207(%L, ''backflush'', ''cumulative'', %L, NULL, ''go live'')',
  '52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000000f1'));

-- ---------------------------------------------------------------------
-- 3. DX3 on order A (film 0.05 kg per unit).
-- ---------------------------------------------------------------------
DO $dx3$
DECLARE
  F uuid := '52070207-0000-0000-0000-0000000002f1';
  v jsonb; v_sle bigint; v_bin numeric; v_wip numeric; v_unit numeric; v_val numeric; n integer;
BEGIN
  -- M1: manual 30 before any record.
  PERFORM pg_temp.manual('M1', 'a', F, 30);
  PERFORM pg_temp.eq('M1 net', pg_temp.net('a'), 30);
  PERFORM pg_temp.eq('M1 expected', pg_temp.expected('a'), 0);

  -- R1: 780 good + 20 spoiled (C2: 800 units) -> expected 40, issue 10.
  v := pg_temp.record('R1', 'a', 780, 20, 300);
  PERFORM pg_temp.eq('R1 expected (good + spoiled)', pg_temp.expected('a'), 40);
  PERFORM pg_temp.eq('R1 backflush', (v->'backflush'->'issued'->0->>'quantity')::numeric, 10);
  PERFORM pg_temp.eq('R1 net', pg_temp.net('a'), 40);

  -- R2: +200 -> expected 50, issue 10.
  v := pg_temp.record('R2', 'a', 200, 0, 280);
  PERFORM pg_temp.eq('R2 backflush', (v->'backflush'->'issued'->0->>'quantity')::numeric, 10);
  PERFORM pg_temp.eq('R2 net', pg_temp.net('a'), 50);

  -- X2, correction DOWN: R2 200 -> 100. Expected 45; the 10 of R2 is reversed at its own value; issue 5.
  v_bin := pg_temp.bin(F);
  v := pg_temp.pr('recorder', 'correct R2 down', format('public.rpc_correct_production_record_207(%L, %L, 100, 0, ''miscounted'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('R2'), '52070207-0000-0000-0000-00000000ca01'));
  INSERT INTO pr_ids VALUES ('R2v2', (v->>'id')::uuid);
  IF (v->>'replayed')::boolean THEN RAISE EXCEPTION 'PR207_CORRECTION_FIRST_REPLAYED'; END IF;
  PERFORM pg_temp.pr('recorder', 'submit R2v2', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('R2v2')));
  PERFORM pg_temp.eq('before approval the original still counts', pg_temp.expected('a'), 50);
  v := pg_temp.approve('R2v2');
  PERFORM pg_temp.eq('R2v2 expected', pg_temp.expected('a'), 45);
  PERFORM pg_temp.eq('R2v2 reversed', (v->'backflush'->'reversed'->0->>'quantity')::numeric, 10);
  PERFORM pg_temp.eq('R2v2 reversed value = original', (v->'backflush'->'reversed'->0->>'value')::numeric,
    (SELECT value FROM wardah_internal.mfg_issue_movements_207 WHERE record_id = pg_temp.id('R2') AND kind = 'backflush'));
  PERFORM pg_temp.eq('R2v2 issued', (v->'backflush'->'issued'->0->>'quantity')::numeric, 5);
  PERFORM pg_temp.eq('R2v2 net', pg_temp.net('a'), 45);
  PERFORM pg_temp.eq('R2v2 bin: +10 back, -5 out', pg_temp.bin(F), v_bin + 10 - 5);
  IF (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = pg_temp.id('R2')) <> 'approved' THEN
    RAISE EXCEPTION 'PR207_ORIGINAL_NOT_KEPT';
  END IF;

  -- Replay by the same key, and a repeated approval: no new record, no movement, balances unchanged.
  v_sle := pg_temp.sle(); v_bin := pg_temp.bin(F); v_wip := pg_temp.wip('a');
  v := pg_temp.pr('recorder', 'correction replay', format('public.rpc_correct_production_record_207(%L, %L, 100, 0, ''miscounted'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('R2'), '52070207-0000-0000-0000-00000000ca01'));
  IF NOT (v->>'replayed')::boolean OR (v->>'id')::uuid <> pg_temp.id('R2v2') THEN RAISE EXCEPTION 'PR207_REPLAY: %', v; END IF;
  PERFORM pg_temp.pr('recorder', 'same key, other quantity', format('public.rpc_correct_production_record_207(%L, %L, 90, 0, ''miscounted'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('R2'), '52070207-0000-0000-0000-00000000ca01'), 'MFG_PRODUCTION_IDEMPOTENCY_CONFLICT');
  PERFORM pg_temp.approve('R2v2', 'MFG_PRODUCTION_STATUS_INVALID: approved');
  PERFORM pg_temp.pr('recorder', 'replaced record cannot be corrected again', format(
    'public.rpc_correct_production_record_207(%L, %L, 120, 0, ''again'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('R2')), 'MFG_CORRECTION_TARGET_NOT_CURRENT');
  PERFORM pg_temp.eq('replay: ledger rows', pg_temp.sle(), v_sle);
  PERFORM pg_temp.eq('replay: bin', pg_temp.bin(F), v_bin);
  PERFORM pg_temp.eq('replay: WIP', pg_temp.wip('a'), v_wip);
  PERFORM pg_temp.eq('replay: net', pg_temp.net('a'), 45);
  PERFORM pg_temp.eq('replay: one correction record', (SELECT count(*) FROM wardah_internal.mfg_record_corrections_207
    WHERE original_record_id = pg_temp.id('R2')), 1);

  -- M2: manual 8 more (surplus 8).
  PERFORM pg_temp.manual('M2', 'a', F, 8);
  PERFORM pg_temp.eq('M2 net', pg_temp.net('a'), 53);
  -- The average moves (a receipt at 5.00); the return must still use M2's own cost (C6).
  PERFORM public.wardah_apply_stock_incoming('52070207-0000-0000-0000-0000000000a1', F, '52070207-0000-0000-0000-0000000000f1',
    100, 5, 'Opening Stock', gen_random_uuid(), 'PR207-RCPT', CURRENT_DATE, NULL);
  v_unit := (SELECT total_cost / consumed_quantity FROM public.material_consumption WHERE id = pg_temp.id('M2'));
  IF v_unit = (SELECT valuation_rate FROM public.bins WHERE product_id = F AND warehouse_id = '52070207-0000-0000-0000-0000000000f1') THEN
    RAISE EXCEPTION 'PR207_AVERAGE_DID_NOT_MOVE';
  END IF;
  v_wip := pg_temp.wip('a'); v_bin := pg_temp.bin(F);
  PERFORM pg_temp.pr('member', 'return needs its key', format('public.rpc_return_material_issue_207(%L, %L, 5, ''back'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('M2')), 'MFG_ISSUE_PERMISSION_DENIED');
  v := pg_temp.pr('issuer', 'return 5 of M2', format('public.rpc_return_material_issue_207(%L, %L, 5, ''over-issued'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('M2'), '52070207-0000-0000-0000-00000000ca02'));
  v_val := 5 * v_unit;
  PERFORM pg_temp.eq('C6 return value = original cost', (v->>'value')::numeric, v_val);
  PERFORM pg_temp.eq('C6 WIP reduced by the original cost', pg_temp.wip('a'), v_wip - v_val);
  PERFORM pg_temp.eq('return bin', pg_temp.bin(F), v_bin + 5);
  PERFORM pg_temp.eq('return net', pg_temp.net('a'), 48);
  PERFORM pg_temp.pr('issuer', 'return beyond the issue', format('public.rpc_return_material_issue_207(%L, %L, 4, ''x'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('M2')), 'MFG_ISSUE_RETURN_EXCEEDS_ISSUE');
  v := pg_temp.pr('issuer', 'return replay', format('public.rpc_return_material_issue_207(%L, %L, 5, ''over-issued'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('M2'), '52070207-0000-0000-0000-00000000ca02'));
  IF NOT (v->>'replayed')::boolean THEN RAISE EXCEPTION 'PR207_RETURN_REPLAY'; END IF;
  PERFORM pg_temp.eq('return replay net', pg_temp.net('a'), 48);

  -- R3: +100 -> expected 50, issue 2.
  v := pg_temp.record('R3', 'a', 100, 0, 260);
  PERFORM pg_temp.eq('R3 backflush', (v->'backflush'->'issued'->0->>'quantity')::numeric, 2);
  PERFORM pg_temp.eq('R3 net = expected', pg_temp.net('a'), 50);
  PERFORM pg_temp.eq('R3 expected', pg_temp.expected('a'), 50);

  -- X2, correction UP: R3 100 -> 140. Reverse 2, expected 52, net 48 -> issue 4.
  v := pg_temp.pr('recorder', 'correct R3 up', format('public.rpc_correct_production_record_207(%L, %L, 140, 0, ''late count'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('R3'), '52070207-0000-0000-0000-00000000ca03'));
  INSERT INTO pr_ids VALUES ('R3v2', (v->>'id')::uuid);
  PERFORM pg_temp.pr('recorder', 'submit R3v2', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('R3v2')));
  v := pg_temp.approve('R3v2');
  PERFORM pg_temp.eq('R3v2 reversed', (v->'backflush'->'reversed'->0->>'quantity')::numeric, 2);
  PERFORM pg_temp.eq('R3v2 issued', (v->'backflush'->'issued'->0->>'quantity')::numeric, 4);
  PERFORM pg_temp.eq('R3v2 net = expected 52', pg_temp.net('a'), 52);
  PERFORM pg_temp.eq('R3v2 expected', pg_temp.expected('a'), 52);
  v_sle := pg_temp.sle(); v_bin := pg_temp.bin(F);
  v := pg_temp.pr('recorder', 'correction up replay', format('public.rpc_correct_production_record_207(%L, %L, 140, 0, ''late count'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('R3'), '52070207-0000-0000-0000-00000000ca03'));
  IF NOT (v->>'replayed')::boolean THEN RAISE EXCEPTION 'PR207_REPLAY_UP'; END IF;
  PERFORM pg_temp.eq('replay up: ledger rows', pg_temp.sle(), v_sle);
  PERFORM pg_temp.eq('replay up: bin', pg_temp.bin(F), v_bin);

  -- The ledger of order A, in order: 30, 10, 10, -10, 5, 8, -5, 2, -2, 4.
  IF (SELECT string_agg(CASE WHEN kind IN ('manual','backflush') THEN '' ELSE '-' END || quantity::numeric(12,2)::text, ',' ORDER BY seq)
      FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = pg_temp.mo('a'))
     <> '30.00,10.00,10.00,-10.00,5.00,8.00,-5.00,2.00,-2.00,4.00' THEN
    RAISE EXCEPTION 'PR207_DX3_LEDGER: %', (SELECT string_agg(kind || ':' || quantity, ',' ORDER BY seq)
      FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = pg_temp.mo('a'));
  END IF;
  -- Stock: 1000 + 100 receipt - 52 net.
  PERFORM pg_temp.eq('film bin', pg_temp.bin(F), 1048);
  -- Reservation of A consumed by the net 52.
  PERFORM pg_temp.eq('reservation consumed', (SELECT quantity_consumed FROM public.material_reservations WHERE mo_id = pg_temp.mo('a')), 52);
  -- WIP material cost = signed sum of the ledger values.
  PERFORM pg_temp.eq('WIP = ledger value', pg_temp.wip('a'), (SELECT sum(CASE WHEN kind IN ('manual','backflush') THEN value ELSE -value END)
    FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = pg_temp.mo('a')));
  -- Every backflush and reversal has its own stock ledger row.
  SELECT count(*) INTO n FROM wardah_internal.mfg_issue_movements_207 m
  WHERE m.mo_id = pg_temp.mo('a') AND m.kind <> 'manual'
    AND NOT EXISTS (SELECT 1 FROM public.stock_ledger_entries s WHERE s.source_line_id = m.id);
  PERFORM pg_temp.eq('every movement has its stock row', n, 0);
  RAISE NOTICE 'PR207_DX3_OK';
END
$dx3$;

-- ---------------------------------------------------------------------
-- 4. X5: first component in stock, second short -> nothing at all happens.
-- ---------------------------------------------------------------------
DO $x5$
DECLARE
  P1 uuid := '52070207-0000-0000-0000-0000000002a1'; P2 uuid := '52070207-0000-0000-0000-0000000002b1';
  v_sle bigint; v_wip numeric;
BEGIN
  PERFORM pg_temp.record('RB', 'b', 5, 0, 240, false);
  v_sle := pg_temp.sle(); v_wip := pg_temp.wip('b');
  PERFORM pg_temp.approve('RB', 'INSUFFICIENT_UNRESERVED_STOCK');
  IF (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = pg_temp.id('RB')) <> 'submitted' THEN
    RAISE EXCEPTION 'PR207_X5_STATUS_CHANGED';
  END IF;
  PERFORM pg_temp.eq('X5 P1 bin unchanged', pg_temp.bin(P1), 100);
  PERFORM pg_temp.eq('X5 P2 bin unchanged', pg_temp.bin(P2), 1);
  PERFORM pg_temp.eq('X5 ledger rows unchanged', pg_temp.sle(), v_sle);
  PERFORM pg_temp.eq('X5 WIP unchanged', pg_temp.wip('b'), v_wip);
  PERFORM pg_temp.eq('X5 no movements', (SELECT count(*) FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = pg_temp.mo('b')), 0);
  PERFORM pg_temp.eq('X5 reservations untouched', (SELECT sum(COALESCE(quantity_consumed, 0)) FROM public.material_reservations
    WHERE mo_id = pg_temp.mo('b')), 0);
  PERFORM pg_temp.eq('X5 no result stored', (SELECT count(*) FROM wardah_internal.mfg_backflush_results_207 WHERE record_id = pg_temp.id('RB')), 0);
  RAISE NOTICE 'PR207_X5_ALL_OR_NOTHING_OK';
END
$x5$;

-- ---------------------------------------------------------------------
-- 4b. Codex P1: posted consumption outside the issue ledger (a pre-207 or non-manual row the backfill could
--     not carry) blocks the automatic issue of the keys it may touch; a row of another stage does not.
--     Each probe is undone so order B stays as section 4 left it.
-- ---------------------------------------------------------------------
DO $x5b$
DECLARE
  P1 uuid := '52070207-0000-0000-0000-0000000002a1';
BEGIN
  PERFORM pg_temp.eq('4b precondition: nothing unreconciled on B', wardah_internal.mfg_issue_unreconciled_207(
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('b'), '52070207-0000-0000-0000-0000000000e1', ARRAY[P1]), 0);
  BEGIN
    INSERT INTO public.material_consumption (org_id, work_order_id, mo_id, item_id, product_id, stage_id, warehouse_id,
      consumed_quantity, consumption_type, status, total_cost)
    VALUES ('52070207-0000-0000-0000-0000000000a1', pg_temp.wo('b'), pg_temp.mo('b'), P1, P1, NULL,
      '52070207-0000-0000-0000-0000000000f1', 1, 'BACKFLUSH', 'POSTED', 1);
    PERFORM pg_temp.approve('RB', 'MFG_BACKFLUSH_UNRECONCILED_CONSUMPTION');
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'PR207_UNDO';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'PR207_UNDO' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO public.material_consumption (org_id, work_order_id, mo_id, item_id, product_id, stage_id, warehouse_id,
      consumed_quantity, consumption_type, status, total_cost)
    VALUES ('52070207-0000-0000-0000-0000000000a1', pg_temp.wo('b'), pg_temp.mo('b'), P1, P1,
      '52070207-0000-0000-0000-0000000000e2', '52070207-0000-0000-0000-0000000000f1', 1, 'BACKFLUSH', 'POSTED', 1);
    PERFORM pg_temp.approve('RB', 'INSUFFICIENT_UNRESERVED_STOCK');  -- the guard stays silent; X5 decides
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'PR207_UNDO';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'PR207_UNDO' THEN RAISE; END IF;
  END;
  IF (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = pg_temp.id('RB')) <> 'submitted'
     OR EXISTS (SELECT 1 FROM public.material_consumption WHERE mo_id = pg_temp.mo('b')) THEN
    RAISE EXCEPTION 'PR207_4B_NOT_UNDONE';
  END IF;
  RAISE NOTICE 'PR207_UNRECONCILED_GUARD_OK';
END
$x5b$;

-- ---------------------------------------------------------------------
-- 5. C5 substitutes on order C.
-- ---------------------------------------------------------------------
DO $c5$
DECLARE
  F uuid := '52070207-0000-0000-0000-0000000002f1'; S uuid := '52070207-0000-0000-0000-0000000002c1'; v jsonb;
BEGIN
  PERFORM pg_temp.manual('S1', 'c', S, 20);  -- no approved link yet
  PERFORM pg_temp.eq('C5 unlinked substitute is its own surplus', pg_temp.net('c', S), 20);
  PERFORM pg_temp.eq('C5 unlinked does not count on film', pg_temp.net('c'), 0);
  PERFORM pg_temp.pr('issuer', 'substitute needs its key', format(
    'public.rpc_set_material_substitute_207(%L, %L, %L, 0.5, now() - interval ''1 minute'', true, ''approved alt'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', F, S), 'MFG_ISSUE_PERMISSION_DENIED');
  PERFORM pg_temp.pr('settings', 'approve substitute', format(
    'public.rpc_set_material_substitute_207(%L, %L, %L, 0.5, now() - interval ''1 minute'', true, ''approved alt'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', F, S));
  PERFORM pg_temp.manual('S2', 'c', S, 10);  -- 10 x 0.5 = 5 film
  PERFORM pg_temp.eq('C5 linked substitute counts on film', pg_temp.net('c'), 5);
  v := pg_temp.record('RC', 'c', 400, 0, 220);  -- expected 20 film
  PERFORM pg_temp.eq('C5 backflush covers the rest', (v->'backflush'->'issued'->0->>'quantity')::numeric, 15);
  PERFORM pg_temp.eq('C5 film net', pg_temp.net('c'), 20);
  PERFORM pg_temp.eq('C5 substitute surplus unchanged', pg_temp.net('c', S), 20);
  RAISE NOTICE 'PR207_C5_SUBSTITUTE_OK';
END
$c5$;

-- ---------------------------------------------------------------------
-- 6. C3 explicit allocation on order D; 7. C7 variances.
-- ---------------------------------------------------------------------
SELECT pg_temp.pr('settings', 'policy explicit', format(
  'public.rpc_set_mfg_issue_policy_207(%L, ''backflush'', ''explicit'', %L, NULL, ''per-record allocation'')',
  '52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000000f1'));
DO $c3c7$
DECLARE
  F uuid := '52070207-0000-0000-0000-0000000002f1'; v jsonb; v_reason jsonb; v_wrong jsonb;
BEGIN
  PERFORM pg_temp.manual('MD', 'd', F, 15);
  PERFORM pg_temp.record('RD', 'd', 300, 0, 200, false);  -- expected 15, submitted
  PERFORM pg_temp.pr('issuer', 'allocate 10 to RD', format('public.rpc_allocate_material_issue_207(%L, %L, %L, 10, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD'), pg_temp.id('RD')));
  PERFORM pg_temp.pr('issuer', 'allocation beyond the issue', format('public.rpc_allocate_material_issue_207(%L, %L, %L, 6, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD'), pg_temp.id('RD')), 'MFG_ISSUE_ALLOCATION_EXCEEDS_ISSUE');
  v := pg_temp.approve('RD');
  PERFORM pg_temp.eq('C3 explicit: issue = record expected - allocated', (v->'backflush'->'issued'->0->>'quantity')::numeric, 5);
  PERFORM pg_temp.pr('issuer', 'no allocation to an approved record', format('public.rpc_allocate_material_issue_207(%L, %L, %L, 1, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD'), pg_temp.id('RD')), 'MFG_ISSUE_ALLOCATION_RECORD_NOT_OPEN');
  PERFORM pg_temp.eq('C3 unallocated manual remains a surplus', pg_temp.net('d') - pg_temp.expected('d'), 5);

  -- C7: the surplus is unclassified, so the 208 gate counts it; a draft is still allowed (no gate on drafts).
  PERFORM pg_temp.eq('C7 gate counts the variance', wardah_internal.mfg_issue_unclassified_count_207(
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1'), 1);
  PERFORM pg_temp.eq('C7 order A has none', wardah_internal.mfg_issue_unclassified_count_207(
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('a'), '52070207-0000-0000-0000-0000000000e1'), 0);
  -- The list is empty (open pending the factory): nothing can be classified yet.
  PERFORM pg_temp.pr('classifier', 'no reasons and no authority yet', format('public.rpc_classify_issue_variance_207(%L, %L, %L, %L, gen_random_uuid(), NULL, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1', F), 'MFG_ISSUE_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.pr('classifier', 'reasons are settings', format('public.rpc_add_issue_variance_reason_207(%L, ''X'', ''surplus'', ''x'')',
    '52070207-0000-0000-0000-0000000000a1'), 'MFG_ISSUE_PERMISSION_DENIED');
  -- Test-only reasons (the real list is the factory's).
  v_reason := pg_temp.pr('settings', 'add surplus reason', format('public.rpc_add_issue_variance_reason_207(%L, ''TEST-SURPLUS'', ''surplus'', ''test only'')',
    '52070207-0000-0000-0000-0000000000a1'));
  v_wrong := pg_temp.pr('settings', 'add shortage reason', format('public.rpc_add_issue_variance_reason_207(%L, ''TEST-SHORT'', ''shortage'', ''test only'')',
    '52070207-0000-0000-0000-0000000000a1'));
  -- ج7 with a valid reason but no named authority (owner review 2026-11-30): no role holds the classify
  -- key. The org admin passes has_permission for every ordinary key, yet classification is refused;
  -- the stage-cost approval gate stays closed, and quantity approval with automatic issue continues.
  PERFORM pg_temp.eq('C7 no role holds the classify key', (SELECT count(*) FROM public.role_permissions rp
    JOIN public.permissions p ON p.id = rp.permission_id JOIN public.roles r ON r.id = rp.role_id
    WHERE p.permission_key = 'manufacturing.material_variances.classify' AND r.org_id = '52070207-0000-0000-0000-0000000000a1'), 0);
  PERFORM set_config('request.jwt.claim.sub', '52070207-0000-0000-0000-000000000a09', true);
  IF NOT public.has_permission('52070207-0000-0000-0000-000000000a09', '52070207-0000-0000-0000-0000000000a1',
                               'manufacturing.material_variances.classify') THEN
    RAISE EXCEPTION 'PR207_C7_PRECONDITION: the org admin should pass has_permission';
  END IF;
  PERFORM pg_temp.pr('admin', 'org admin cannot classify without a named authority', format('public.rpc_classify_issue_variance_207(%L, %L, %L, %L, %L, NULL, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1', F, v_reason->>'id'), 'MFG_ISSUE_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.pr('classifier', 'role without the key', format('public.rpc_classify_issue_variance_207(%L, %L, %L, %L, %L, NULL, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1', F, v_reason->>'id'), 'MFG_ISSUE_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.eq('C7 nothing classified', (SELECT count(*) FROM wardah_internal.mfg_issue_variance_classifications_207 c
    JOIN wardah_internal.mfg_issue_keys_207 k ON k.id = c.key_id WHERE k.mo_id = pg_temp.mo('d')), 0);
  PERFORM pg_temp.eq('C7 stage-cost approval gate still closed', wardah_internal.mfg_issue_unclassified_count_207(
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1'), 1);
  -- Quantity approval and the automatic issue go on while the variance is unclassified.
  v := pg_temp.record('RD2', 'd', 100, 0, 150);
  PERFORM pg_temp.eq('C7 approval still issues (100 x 0.05)', (v->'backflush'->'issued'->0->>'quantity')::numeric, 5);
  PERFORM pg_temp.eq('C7 the surplus is unchanged', pg_temp.net('d') - pg_temp.expected('d'), 5);
  -- The owner names the authority later by granting the key to a role (an audited role grant, not code).
  INSERT INTO public.role_permissions (role_id, permission_id)
  SELECT '52070207-0000-0000-0000-0000000000c7', id FROM public.permissions WHERE permission_key = 'manufacturing.material_variances.classify';
  PERFORM pg_temp.pr('member', 'classify needs its key', format('public.rpc_classify_issue_variance_207(%L, %L, %L, %L, %L, NULL, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1', F, v_reason->>'id'), 'MFG_ISSUE_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.pr('admin', 'the admin still needs an explicit grant', format('public.rpc_classify_issue_variance_207(%L, %L, %L, %L, %L, NULL, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1', F, v_reason->>'id'), 'MFG_ISSUE_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.pr('classifier', 'reason kind must match', format('public.rpc_classify_issue_variance_207(%L, %L, %L, %L, %L, NULL, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1', F, v_wrong->>'id'), 'MFG_VARIANCE_REASON_KIND_MISMATCH');
  PERFORM pg_temp.pr('classifier', 'classify', format('public.rpc_classify_issue_variance_207(%L, %L, %L, %L, %L, ''kept for next run'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1', F, v_reason->>'id'));
  PERFORM pg_temp.eq('C7 classified', wardah_internal.mfg_issue_unclassified_count_207(
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1'), 0);
  -- A later movement changes net: unclassified again.
  PERFORM pg_temp.pr('issuer', 'return 1', format('public.rpc_return_material_issue_207(%L, %L, 1, ''back'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD')));
  PERFORM pg_temp.eq('C7 unclassified after a change', wardah_internal.mfg_issue_unclassified_count_207(
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1'), 1);
  -- Read RPC.
  v := pg_temp.pr('approver', 'read', format('public.rpc_get_mo_material_issue_207(%L, %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d')));
  IF jsonb_array_length(v->'components') <> 1 OR (v->'components'->0->>'unclassified')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'PR207_READ: %', v;
  END IF;
  RAISE NOTICE 'PR207_C3_C7_OK';
END
$c3c7$;

-- ---------------------------------------------------------------------
-- 6b. Codex P2: an allocation to a record that is then rejected or withdrawn stops holding the issue.
--     The allocation rows stay (append-only); the issue can be returned or allocated again.
-- ---------------------------------------------------------------------
DO $c6b$
DECLARE
  F uuid := '52070207-0000-0000-0000-0000000002f1'; v_net numeric;
BEGIN
  v_net := pg_temp.net('d');
  PERFORM pg_temp.manual('MD3', 'd', F, 4);
  PERFORM pg_temp.record('RW1', 'd', 100, 0, 120, false);
  PERFORM pg_temp.pr('issuer', 'allocate all of MD3 to RW1', format('public.rpc_allocate_material_issue_207(%L, %L, %L, 4, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD3'), pg_temp.id('RW1')));
  PERFORM pg_temp.pr('issuer', 'a live allocation holds the issue', format('public.rpc_return_material_issue_207(%L, %L, 1, ''back'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD3')), 'MFG_ISSUE_RETURN_EXCEEDS_ISSUE');
  PERFORM pg_temp.pr('approver', 'reject RW1', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''reject'', ''wrong shift'')',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('RW1')));
  PERFORM pg_temp.eq('P2 rejected record holds nothing', wardah_internal.mfg_issue_allocated_207(pg_temp.id('MD3')), 0);
  PERFORM pg_temp.pr('issuer', 'return after the rejection', format('public.rpc_return_material_issue_207(%L, %L, 1, ''back'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD3')));
  PERFORM pg_temp.record('RW2', 'd', 60, 0, 110, false);
  PERFORM pg_temp.pr('issuer', 'reallocate to a replacement record', format('public.rpc_allocate_material_issue_207(%L, %L, %L, 3, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD3'), pg_temp.id('RW2')));
  PERFORM pg_temp.pr('issuer', 'the replacement allocation holds', format('public.rpc_allocate_material_issue_207(%L, %L, %L, 1, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD3'), pg_temp.id('RW2')), 'MFG_ISSUE_ALLOCATION_EXCEEDS_ISSUE');
  PERFORM pg_temp.pr('recorder', 'withdraw RW2', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''withdraw'', ''entered twice'')',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('RW2')));
  PERFORM pg_temp.eq('P2 withdrawn record holds nothing', wardah_internal.mfg_issue_allocated_207(pg_temp.id('MD3')), 0);
  PERFORM pg_temp.pr('issuer', 'return the rest after the withdrawal', format('public.rpc_return_material_issue_207(%L, %L, 3, ''back'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD3')));
  PERFORM pg_temp.eq('P2 allocation history kept', (SELECT count(*) FROM wardah_internal.mfg_issue_allocations_207
    WHERE material_consumption_id = pg_temp.id('MD3')), 2);
  PERFORM pg_temp.eq('P2 net back where it was', pg_temp.net('d'), v_net);
  RAISE NOTICE 'PR207_ABANDONED_ALLOCATION_RELEASED_OK';
END
$c6b$;

-- ---------------------------------------------------------------------
-- 6c. Codex P2 (downward correction, owner 2026-12-02): an approved correction that lowers the expected of
--     its chain below what is explicitly allocated releases the excess, once, with an audit row naming the
--     amount and the correction. Allocate 10, correct to 6: 4 released; a replay by the same key changes
--     nothing and the allocation stays at 6. Policy is explicit allocation here.
-- ---------------------------------------------------------------------
DO $c6c$
DECLARE
  F uuid := '52070207-0000-0000-0000-0000000002f1';
  v jsonb; v_key uuid; v_audit bigint; v_rel record;
BEGIN
  PERFORM pg_temp.manual('MD4', 'd', F, 10);
  PERFORM pg_temp.record('RC1', 'd', 200, 0, 100, false);  -- expected 10, submitted
  PERFORM pg_temp.pr('issuer', 'allocate all 10 of MD4 to RC1', format('public.rpc_allocate_material_issue_207(%L, %L, %L, 10, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD4'), pg_temp.id('RC1')));
  v := pg_temp.approve('RC1');
  PERFORM pg_temp.eq('6c the allocation covers RC1', jsonb_array_length(v->'backflush'->'issued'), 0);
  PERFORM pg_temp.eq('6c allocated 10', wardah_internal.mfg_issue_allocated_207(pg_temp.id('MD4')), 10);
  PERFORM pg_temp.pr('issuer', 'the allocation holds all of MD4', format('public.rpc_return_material_issue_207(%L, %L, 1, ''back'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD4')), 'MFG_ISSUE_RETURN_EXCEEDS_ISSUE');
  SELECT count(*) INTO v_audit FROM public.audit_logs
  WHERE org_id = '52070207-0000-0000-0000-0000000000a1' AND action = 'manufacturing.material_issue.allocation_release';

  -- Correct RC1 200 -> 120: expected 6.
  v := pg_temp.pr('recorder', 'correct RC1 down', format('public.rpc_correct_production_record_207(%L, %L, 120, 0, ''recount'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('RC1'), '52070207-0000-0000-0000-00000000ca06'));
  INSERT INTO pr_ids VALUES ('RC1v2', (v->>'id')::uuid);
  PERFORM pg_temp.pr('recorder', 'submit RC1v2', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('RC1v2')));
  PERFORM pg_temp.eq('6c before approval the allocation still holds 10', wardah_internal.mfg_issue_allocated_207(pg_temp.id('MD4')), 10);
  v := pg_temp.approve('RC1v2');
  PERFORM pg_temp.eq('6c one release in the result', jsonb_array_length(v->'backflush'->'released'), 1);
  PERFORM pg_temp.eq('6c released 4', (v->'backflush'->'released'->0->>'quantity')::numeric, 4);
  PERFORM pg_temp.eq('6c no stock movement for a release', jsonb_array_length(v->'backflush'->'issued')
    + jsonb_array_length(v->'backflush'->'reversed'), 0);
  PERFORM pg_temp.eq('6c allocation now 6', wardah_internal.mfg_issue_allocated_207(pg_temp.id('MD4')), 6);
  v_key := wardah_internal.mfg_issue_key_id_207(pg_temp.mo('d'), '52070207-0000-0000-0000-0000000000e1', F);
  PERFORM pg_temp.eq('6c chain holds 6', wardah_internal.mfg_issue_root_allocated_207(pg_temp.id('RC1'), v_key), 6);
  SELECT count(*) AS n, sum(x.quantity) AS q, min(x.correction_record_id::text) AS rec, min(x.allocation_id::text) AS alloc
  INTO v_rel FROM wardah_internal.mfg_issue_allocation_releases_207 x
  JOIN wardah_internal.mfg_issue_allocations_207 a ON a.id = x.allocation_id
  WHERE a.material_consumption_id = pg_temp.id('MD4');
  IF v_rel.n <> 1 OR v_rel.q <> 4 OR v_rel.rec <> pg_temp.id('RC1v2')::text THEN
    RAISE EXCEPTION 'PR207_6C_RELEASE_ROW: %', to_jsonb(v_rel);
  END IF;
  IF (SELECT count(*) FROM public.audit_logs
      WHERE org_id = '52070207-0000-0000-0000-0000000000a1' AND action = 'manufacturing.material_issue.allocation_release'
        AND entity_id = pg_temp.id('MD4')::text AND (new_data->>'quantity')::numeric = 4
        AND new_data->>'correction_record_id' = pg_temp.id('RC1v2')::text
        AND new_data->>'original_record_id' = pg_temp.id('RC1')::text
        AND new_data->>'allocation_id' = v_rel.alloc) <> 1
     OR (SELECT count(*) FROM public.audit_logs
         WHERE org_id = '52070207-0000-0000-0000-0000000000a1' AND action = 'manufacturing.material_issue.allocation_release') <> v_audit + 1 THEN
    RAISE EXCEPTION 'PR207_6C_AUDIT';
  END IF;

  -- The same request again: the correction replays, a second approval is refused, nothing more is released.
  v := pg_temp.pr('recorder', 'correction replay', format('public.rpc_correct_production_record_207(%L, %L, 120, 0, ''recount'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('RC1'), '52070207-0000-0000-0000-00000000ca06'));
  IF NOT (v->>'replayed')::boolean OR (v->>'id')::uuid <> pg_temp.id('RC1v2') THEN RAISE EXCEPTION 'PR207_6C_REPLAY: %', v; END IF;
  PERFORM pg_temp.approve('RC1v2', 'MFG_PRODUCTION_STATUS_INVALID: approved');
  PERFORM pg_temp.eq('6c replay: allocation still 6', wardah_internal.mfg_issue_allocated_207(pg_temp.id('MD4')), 6);
  PERFORM pg_temp.eq('6c replay: one release row', (SELECT count(*) FROM wardah_internal.mfg_issue_allocation_releases_207 x
    JOIN wardah_internal.mfg_issue_allocations_207 a ON a.id = x.allocation_id WHERE a.material_consumption_id = pg_temp.id('MD4')), 1);
  PERFORM pg_temp.eq('6c replay: one audit row', (SELECT count(*) FROM public.audit_logs
    WHERE org_id = '52070207-0000-0000-0000-0000000000a1' AND action = 'manufacturing.material_issue.allocation_release'), v_audit + 1);

  -- The released 4 are free: they can be returned, and no more.
  PERFORM pg_temp.pr('issuer', 'return the released 4', format('public.rpc_return_material_issue_207(%L, %L, 4, ''surplus after recount'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD4')));
  PERFORM pg_temp.pr('issuer', 'the 6 still allocated stay held', format('public.rpc_return_material_issue_207(%L, %L, 0.5, ''back'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MD4')), 'MFG_ISSUE_RETURN_EXCEEDS_ISSUE');
  -- The read model shows the release.
  v := pg_temp.pr('approver', 'read releases', format('public.rpc_get_mo_material_issue_207(%L, %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('d')));
  PERFORM pg_temp.eq('6c read model release', jsonb_array_length(v->'allocation_releases'), 1);
  RAISE NOTICE 'PR207_DOWNWARD_CORRECTION_RELEASE_OK';
END
$c6c$;

-- ---------------------------------------------------------------------
-- 6d. Codex P2 (cross-period WIP, owner 2026-12-02): a reversal or return credits the WIP log that the
--     original issue charged, not the current period's log. Order X (policy explicit, nothing allocated):
--     issues in period 1 (log L1), then the period turns (L1 ends yesterday, L2 is today's open log).
--     With L1 open the credit lands on L1; with L1 closed the request is refused and every balance stays.
-- ---------------------------------------------------------------------
DO $c6d$
DECLARE
  F uuid := '52070207-0000-0000-0000-0000000002f1';
  L1 uuid; L2 uuid; v jsonb; c1 numeric; c2 numeric; v_unit numeric; v_val numeric;
  v_sle bigint; v_bin numeric; v_net numeric; v_n integer;
BEGIN
  SELECT id INTO L1 FROM public.stage_wip_log WHERE mo_id = pg_temp.mo('e');
  PERFORM pg_temp.manual('ME1', 'e', F, 5);
  v := pg_temp.record('RE1', 'e', 100, 0, 80);
  PERFORM pg_temp.eq('6d RE1 backflush 5 in period 1', (v->'backflush'->'issued'->0->>'quantity')::numeric, 5);
  v := pg_temp.record('RE2', 'e', 40, 0, 70);
  PERFORM pg_temp.eq('6d RE2 backflush 2 in period 1', (v->'backflush'->'issued'->0->>'quantity')::numeric, 2);
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = pg_temp.mo('e') AND stage_wip_log_id IS DISTINCT FROM L1) THEN
    RAISE EXCEPTION 'PR207_6D_PERIOD1_LOG';
  END IF;

  -- The period turns (fixture, as the owner, with the 194 guard paused for the period change only).
  ALTER TABLE public.stage_wip_log DISABLE TRIGGER zz_guard_stage_wip_write_194;
  UPDATE public.stage_wip_log SET period_start = CURRENT_DATE - 40, period_end = CURRENT_DATE - 1 WHERE id = L1;
  ALTER TABLE public.stage_wip_log ENABLE TRIGGER zz_guard_stage_wip_write_194;
  INSERT INTO public.stage_wip_log (org_id, mo_id, stage_id, period_start, period_end)
  VALUES ('52070207-0000-0000-0000-0000000000a1', pg_temp.mo('e'), '52070207-0000-0000-0000-0000000000e1', CURRENT_DATE, CURRENT_DATE + 30)
  RETURNING id INTO L2;
  SELECT cost_material INTO c1 FROM public.stage_wip_log WHERE id = L1;
  SELECT COALESCE(cost_material, 0) INTO c2 FROM public.stage_wip_log WHERE id = L2;
  PERFORM pg_temp.eq('6d L2 starts empty', c2, 0);

  -- Open original. A correction approved in period 2 reverses RE1's backflush on L1 and issues on L2.
  v := pg_temp.pr('recorder', 'correct RE1 in period 2', format('public.rpc_correct_production_record_207(%L, %L, 60, 0, ''recount'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('RE1'), '52070207-0000-0000-0000-00000000ca07'));
  INSERT INTO pr_ids VALUES ('RE1v2', (v->>'id')::uuid);
  PERFORM pg_temp.pr('recorder', 'submit RE1v2', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('RE1v2')));
  v := pg_temp.approve('RE1v2');
  PERFORM pg_temp.eq('6d reversed 5', (v->'backflush'->'reversed'->0->>'quantity')::numeric, 5);
  IF (v->'backflush'->'reversed'->0->>'stage_wip_log_id')::uuid <> L1 OR (v->'backflush'->>'stage_wip_log_id')::uuid <> L2 THEN
    RAISE EXCEPTION 'PR207_6D_REVERSAL_LOG: %', v->'backflush';
  END IF;
  PERFORM pg_temp.eq('6d issued 3 in period 2', (v->'backflush'->'issued'->0->>'quantity')::numeric, 3);
  PERFORM pg_temp.eq('6d L1 credited by the reversal', (SELECT cost_material FROM public.stage_wip_log WHERE id = L1),
    c1 - (v->'backflush'->'reversed'->0->>'value')::numeric);
  PERFORM pg_temp.eq('6d L2 charged with the new issue only', (SELECT cost_material FROM public.stage_wip_log WHERE id = L2),
    (v->'backflush'->'issued'->0->>'value')::numeric);

  -- A return in period 2 of a period-1 manual issue credits L1 at the issue's own cost; L2 is untouched.
  SELECT cost_material INTO c1 FROM public.stage_wip_log WHERE id = L1;
  SELECT cost_material INTO c2 FROM public.stage_wip_log WHERE id = L2;
  v_unit := (SELECT total_cost / consumed_quantity FROM public.material_consumption WHERE id = pg_temp.id('ME1'));
  v := pg_temp.pr('issuer', 'return 2 of ME1 in period 2', format('public.rpc_return_material_issue_207(%L, %L, 2, ''over-issued'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('ME1')));
  v_val := 2 * v_unit;
  IF (v->>'stage_wip_log_id')::uuid <> L1 THEN RAISE EXCEPTION 'PR207_6D_RETURN_LOG: %', v; END IF;
  PERFORM pg_temp.eq('6d L1 credited by the return', (SELECT cost_material FROM public.stage_wip_log WHERE id = L1), c1 - v_val);
  PERFORM pg_temp.eq('6d L2 untouched by the return', (SELECT cost_material FROM public.stage_wip_log WHERE id = L2), c2);

  -- Each period's balance is the signed sum of the ledger rows that name its log.
  SELECT count(*) INTO v_n FROM public.stage_wip_log w
  WHERE w.id IN (L1, L2) AND w.cost_material IS DISTINCT FROM (
    SELECT COALESCE(sum(CASE WHEN m.kind IN ('manual','backflush') THEN m.value ELSE -m.value END), 0)
    FROM wardah_internal.mfg_issue_movements_207 m WHERE m.stage_wip_log_id = w.id);
  PERFORM pg_temp.eq('6d each period balances to its ledger', v_n, 0);

  -- Closed original (fixture, as the 194 close would set it). The correction of RE2 and a return of ME1
  -- both need L1: refused with a clear code, and nothing moves.
  ALTER TABLE public.stage_wip_log DISABLE TRIGGER zz_guard_stage_wip_write_194;
  UPDATE public.stage_wip_log SET is_closed = true, closed_at = now() WHERE id = L1;
  ALTER TABLE public.stage_wip_log ENABLE TRIGGER zz_guard_stage_wip_write_194;
  SELECT cost_material INTO c1 FROM public.stage_wip_log WHERE id = L1;
  SELECT cost_material INTO c2 FROM public.stage_wip_log WHERE id = L2;
  v_sle := pg_temp.sle(); v_bin := pg_temp.bin(F); v_net := pg_temp.net('e');
  v := pg_temp.pr('recorder', 'correct RE2 after L1 closed', format('public.rpc_correct_production_record_207(%L, %L, 20, 0, ''recount'', %L)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('RE2'), '52070207-0000-0000-0000-00000000ca08'));
  INSERT INTO pr_ids VALUES ('RE2v2', (v->>'id')::uuid);
  PERFORM pg_temp.pr('recorder', 'submit RE2v2', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('RE2v2')));
  PERFORM pg_temp.approve('RE2v2', 'MFG_ISSUE_ORIGINAL_WIP_CLOSED: ' || L1::text);
  PERFORM pg_temp.pr('issuer', 'return of ME1 after L1 closed', format('public.rpc_return_material_issue_207(%L, %L, 1, ''back'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('ME1')), 'MFG_ISSUE_ORIGINAL_WIP_CLOSED: ' || L1::text);
  PERFORM pg_temp.eq('6d closed: L1 unchanged', (SELECT cost_material FROM public.stage_wip_log WHERE id = L1), c1);
  PERFORM pg_temp.eq('6d closed: L2 unchanged', (SELECT cost_material FROM public.stage_wip_log WHERE id = L2), c2);
  PERFORM pg_temp.eq('6d closed: no stock row', pg_temp.sle(), v_sle);
  PERFORM pg_temp.eq('6d closed: bin unchanged', pg_temp.bin(F), v_bin);
  PERFORM pg_temp.eq('6d closed: net unchanged', pg_temp.net('e'), v_net);
  IF (SELECT status FROM wardah_internal.mfg_production_records_206 WHERE id = pg_temp.id('RE2v2')) <> 'submitted'
     OR EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 x JOIN wardah_internal.mfg_issue_movements_207 m
                ON m.id = x.reverses_movement_id WHERE m.record_id = pg_temp.id('RE2')) THEN
    RAISE EXCEPTION 'PR207_6D_CLOSED_NOT_ALL_OR_NOTHING';
  END IF;

  -- An issue of period 2 stays returnable while its own log is open.
  PERFORM pg_temp.manual('ME2', 'e', F, 2);
  IF (SELECT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207
      WHERE material_consumption_id = pg_temp.id('ME2') AND kind = 'manual') <> L2 THEN
    RAISE EXCEPTION 'PR207_6D_PERIOD2_CAPTURE';
  END IF;
  v := pg_temp.pr('issuer', 'return of a period-2 issue', format('public.rpc_return_material_issue_207(%L, %L, 1, ''back'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('ME2')));
  IF (v->>'stage_wip_log_id')::uuid <> L2 THEN RAISE EXCEPTION 'PR207_6D_PERIOD2_RETURN'; END IF;
  SELECT count(*) INTO v_n FROM public.stage_wip_log w
  WHERE w.id IN (L1, L2) AND w.cost_material IS DISTINCT FROM (
    SELECT COALESCE(sum(CASE WHEN m.kind IN ('manual','backflush') THEN m.value ELSE -m.value END), 0)
    FROM wardah_internal.mfg_issue_movements_207 m WHERE m.stage_wip_log_id = w.id);
  PERFORM pg_temp.eq('6d each period still balances to its ledger', v_n, 0);
  RAISE NOTICE 'PR207_CROSS_PERIOD_WIP_OK';
END
$c6d$;

-- ---------------------------------------------------------------------
-- 7b. The same material on more than one snapshot line (owner review 2026-11-30). The issue balance
--     is per (order, stage, component). Twice in ONE stage of a snapshot: the approval is refused, so a
--     balance never has to be split between lines. In two stages (order F: film 0.05 in extrusion and
--     0.02 in lamination): two keys; a substitute issued in extrusion and an explicit allocation stay on
--     the extrusion line, and the lamination line keeps its own issue. Policy is explicit allocation here.
-- ---------------------------------------------------------------------
DO $lines$
DECLARE
  F uuid := '52070207-0000-0000-0000-0000000002f1';
  S uuid := '52070207-0000-0000-0000-0000000002c1';
  E1 uuid := '52070207-0000-0000-0000-0000000000e1';
  E2 uuid := '52070207-0000-0000-0000-0000000000e2';
  v jsonb; v_rf2 jsonb; v_film numeric; v_sub numeric;
BEGIN
  -- Twice in one stage: refused at snapshot approval, naming the component; the snapshot stays a draft.
  v := pg_temp.pr('planner', 'snapshot with film twice in one stage', format('public.rpc_create_mo_bom_snapshot_206(%L, %L, NULL, NULL, NULL, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('0')));
  PERFORM pg_temp.pr('snapappr', 'approval refused', format('public.rpc_approve_mo_bom_snapshot_206(%L, %L)',
    '52070207-0000-0000-0000-0000000000a1', v->>'id'), 'MFG_SNAPSHOT_COMPONENT_REPEATED_IN_STAGE: ' || F::text);
  PERFORM pg_temp.eq('duplicate snapshot stays draft',
    (SELECT count(*) FROM wardah_internal.mo_bom_snapshots_206 WHERE id = (v->>'id')::uuid AND status = 'draft'), 1);

  -- Order F, two stages. Substitute issue in extrusion: 10 kg SUB = 5 kg film (approved factor 0.5).
  v_film := pg_temp.bin(F); v_sub := pg_temp.bin(S);
  PERFORM pg_temp.manual('MF', 'f', S, 10);
  PERFORM pg_temp.eq('substitute lands on the extrusion line',
    (SELECT sum(m.quantity) FROM wardah_internal.mfg_issue_movements_207 m
     WHERE m.key_id = wardah_internal.mfg_issue_key_id_207(pg_temp.mo('f'), E1, F) AND m.substitute_id IS NOT NULL), 5);
  PERFORM pg_temp.eq('nothing on the lamination line', (SELECT count(*) FROM wardah_internal.mfg_issue_movements_207 m
     WHERE m.mo_id = pg_temp.mo('f') AND m.stage_id = E2), 0);
  -- Records: RF1 extrusion 100 (expects 5 film), RF2 lamination 100 (expects 2 film).
  PERFORM pg_temp.record('RF1', 'f', 100, 0, 120, false);
  v_rf2 := pg_temp.pr('recorder', 'RF2 record', format(
    'public.rpc_record_production_206(%L, %L, 20, %L, 100, 0, now() - interval ''100 minutes'', now() - interval ''99 minutes'', ''RF2'', gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('f'), '52070207-0000-0000-0000-0000000004f2'));
  INSERT INTO pr_ids VALUES ('RF2', (v_rf2->>'id')::uuid);
  PERFORM pg_temp.pr('recorder', 'RF2 submit', format('public.rpc_transition_production_entry_206(%L, ''record'', %L, ''submit'', NULL)',
    '52070207-0000-0000-0000-0000000000a1', v_rf2->>'id'));
  -- Explicit allocation of the substitute issue: to the extrusion record only.
  PERFORM pg_temp.pr('issuer', 'allocate the substitute issue to RF1', format('public.rpc_allocate_material_issue_207(%L, %L, %L, 5, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MF'), pg_temp.id('RF1')));
  PERFORM pg_temp.pr('issuer', 'not to the lamination record', format('public.rpc_allocate_material_issue_207(%L, %L, %L, 1, gen_random_uuid())',
    '52070207-0000-0000-0000-0000000000a1', pg_temp.id('MF'), pg_temp.id('RF2')), 'MFG_ISSUE_ALLOCATION_SCOPE_INVALID');
  v := pg_temp.approve('RF1');
  PERFORM pg_temp.eq('RF1 fully covered by the allocated substitute', COALESCE(jsonb_array_length(v->'backflush'->'issued'), 0), 0);
  v := pg_temp.approve('RF2');
  PERFORM pg_temp.eq('RF2 issues its own line (100 x 0.02)', (v->'backflush'->'issued'->0->>'quantity')::numeric, 2);
  -- Per line: expected = net, traceable by key and by allocation; total = the two lines.
  PERFORM pg_temp.eq('extrusion expected', wardah_internal.mfg_issue_expected_207(pg_temp.mo('f'), E1, F), 5);
  PERFORM pg_temp.eq('extrusion net', wardah_internal.mfg_issue_net_207(wardah_internal.mfg_issue_key_id_207(pg_temp.mo('f'), E1, F)), 5);
  PERFORM pg_temp.eq('lamination expected', wardah_internal.mfg_issue_expected_207(pg_temp.mo('f'), E2, F), 2);
  PERFORM pg_temp.eq('lamination net', wardah_internal.mfg_issue_net_207(wardah_internal.mfg_issue_key_id_207(pg_temp.mo('f'), E2, F)), 2);
  PERFORM pg_temp.eq('allocation traceable to RF1 on the extrusion line', (SELECT sum(a.quantity) FROM wardah_internal.mfg_issue_allocations_207 a
    WHERE a.root_record_id = pg_temp.id('RF1') AND a.key_id = wardah_internal.mfg_issue_key_id_207(pg_temp.mo('f'), E1, F)), 5);
  PERFORM pg_temp.eq('no allocation on the lamination line', (SELECT count(*) FROM wardah_internal.mfg_issue_allocations_207 a
    WHERE a.key_id = wardah_internal.mfg_issue_key_id_207(pg_temp.mo('f'), E2, F)), 0);
  PERFORM pg_temp.eq('total film-equivalent issued = 7', (SELECT sum(CASE WHEN kind IN ('manual','backflush') THEN quantity ELSE -quantity END)
    FROM wardah_internal.mfg_issue_movements_207 WHERE mo_id = pg_temp.mo('f')), 7);
  PERFORM pg_temp.eq('stock: substitute out 10', v_sub - pg_temp.bin(S), 10);
  PERFORM pg_temp.eq('stock: film out 2 (lamination only)', v_film - pg_temp.bin(F), 2);
  PERFORM pg_temp.eq('no variance on either line', (SELECT count(*) FROM wardah_internal.mfg_issue_variances_207(
    '52070207-0000-0000-0000-0000000000a1', pg_temp.mo('f')) x WHERE x.variance <> 0), 0);
  RAISE NOTICE 'PR207_SAME_MATERIAL_LINES_OK';
END
$lines$;

-- ---------------------------------------------------------------------
-- 8. Append-only history.
-- ---------------------------------------------------------------------
DO $immutable$
BEGIN
  BEGIN
    UPDATE wardah_internal.mfg_issue_movements_207 SET quantity = quantity + 1 WHERE mo_id = pg_temp.mo('a');
    RAISE EXCEPTION 'PR207_MOVEMENT_UPDATED';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;
  BEGIN
    DELETE FROM wardah_internal.mfg_record_corrections_207;
    RAISE EXCEPTION 'PR207_CORRECTION_DELETED';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;
  RAISE NOTICE 'PR207_IMMUTABILITY_OK';
END
$immutable$;

-- ---------------------------------------------------------------------
-- Role templates: a 'manufacturing.%' template must not grant the four new keys (ج7 leaves the
-- classifying authority open); a template that names a key exactly still grants it.
-- ---------------------------------------------------------------------
DO $template$
DECLARE
  v_role uuid;
  v_keys text[];
  c_new CONSTANT text[] := ARRAY['manufacturing.material_issue.allocate', 'manufacturing.material_issue.return',
                                 'manufacturing.material_substitutes.approve', 'manufacturing.material_variances.classify'];
BEGIN
  INSERT INTO public.role_templates (id, name, name_ar, description_ar, category, permission_keys, is_active) VALUES
    ('52070207-0000-0000-0000-0000000008a1', 'pr207 production manager', 'مدير إنتاج', 'قالب اختبار', 'manufacturing',
     ARRAY['manufacturing.%'], true),
    ('52070207-0000-0000-0000-0000000008a2', 'pr207 named classify', 'مصنّف الفروق', 'قالب اختبار', 'manufacturing',
     ARRAY['manufacturing.material_variances.classify'], true);
  PERFORM set_config('request.jwt.claim.sub', '52070207-0000-0000-0000-000000000a09', true);
  v_role := public.create_role_from_template('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000008a1', 'pr207 from wildcard', NULL);
  SELECT array_agg(p.permission_key ORDER BY p.permission_key) INTO v_keys
  FROM public.role_permissions rp JOIN public.permissions p ON p.id = rp.permission_id
  WHERE rp.role_id = v_role AND p.permission_key = ANY (c_new);
  IF v_keys IS NOT NULL THEN
    RAISE EXCEPTION 'PR207_TEMPLATE_WILDCARD_GRANTS_NEW_KEY: %', v_keys;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id = rp.permission_id
                 WHERE rp.role_id = v_role AND p.permission_key = 'manufacturing.production_records.approve') THEN
    RAISE EXCEPTION 'PR207_TEMPLATE_WILDCARD_NO_LONGER_EXPANDS';
  END IF;
  v_role := public.create_role_from_template('52070207-0000-0000-0000-0000000000a1', '52070207-0000-0000-0000-0000000008a2', 'pr207 named key', NULL);
  SELECT array_agg(p.permission_key ORDER BY p.permission_key) INTO v_keys
  FROM public.role_permissions rp JOIN public.permissions p ON p.id = rp.permission_id
  WHERE rp.role_id = v_role;
  IF v_keys IS DISTINCT FROM ARRAY['manufacturing.material_variances.classify'] THEN
    RAISE EXCEPTION 'PR207_TEMPLATE_NAMED_KEY_UNEXPECTED: %', v_keys;
  END IF;
  RAISE NOTICE 'PR207_TEMPLATE_EXPLICIT_KEYS_OK';
END
$template$;

DO $done$ BEGIN RAISE NOTICE 'MATERIAL_BACKFLUSH_207_ACCEPTANCE_OK'; END $done$;
ROLLBACK;
