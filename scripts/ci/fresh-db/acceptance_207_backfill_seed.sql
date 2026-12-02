-- Seed for the Migration 207 backfill acceptance (Codex P1). Runs on a fresh database through 206, BEFORE
-- 207, as the table owner, and is COMMITTED so 207 sees it. It stands in for consumption that was posted in
-- Production through M192 (or earlier paths) before 207 existed:
--   K1 (…0501) MANUAL, POSTED, with stage, product and warehouse     -> carried into the 207 ledger (2.5 kg, 5.00),
--                                                                         naming WIP log …0701 (its posting period)
--   K2 (…0502) MANUAL, POSTED, same key, a second issue               -> carried, same key (1.5 kg, 3.00), log …0702
--   K3 (…0503) BACKFLUSH-typed, POSTED, no stage (a pre-192 row)       -> not carried; blocks backflush of its order
--   K4 (…0504) MANUAL, PENDING                                         -> not carried (never moved stock)
--   K5 (…0505) MANUAL, REVERSED                                        -> not carried
-- The stock and WIP effects of the posted rows are not reproduced: 207 must not move stock for them.
BEGIN;
INSERT INTO public.organizations (id, name, code, timezone) VALUES
  ('52070207-bf00-0000-0000-0000000000a1', 'PR207 BF', 'PR207-BF', 'Asia/Riyadh');
INSERT INTO auth.users (id, email) VALUES ('52070207-bf00-0000-0000-000000000a05', 'issuer@pr207bf.example.test');
INSERT INTO public.work_centers (id, org_id, code, name, is_active) VALUES
  ('52070207-bf00-0000-0000-0000000000d1', '52070207-bf00-0000-0000-0000000000a1', 'WC-EXT', 'Extrusion', true);
INSERT INTO public.manufacturing_stages (id, org_id, code, name, order_sequence, work_center_id, is_active) VALUES
  ('52070207-bf00-0000-0000-0000000000e1', '52070207-bf00-0000-0000-0000000000a1', 'ST-1', 'Extrusion', 10, '52070207-bf00-0000-0000-0000000000d1', true);
INSERT INTO public.warehouses (id, org_id, code, name) VALUES
  ('52070207-bf00-0000-0000-0000000000f1', '52070207-bf00-0000-0000-0000000000a1', 'PR207BF-WH', 'Raw materials');
INSERT INTO wardah_internal.mfg_cost_policy_versions
  (org_id, version_no, effective_from, labor_cost_source, default_labor_rate_per_hour, pin_event, idempotency_key, payload_hash)
VALUES ('52070207-bf00-0000-0000-0000000000a1', 1,
        wardah_internal.mfg_cost_policy_org_today_204('52070207-bf00-0000-0000-0000000000a1', true) - 60,
        'work_center_rate', 30, 'mo_created', gen_random_uuid(), 'pr207bf');
INSERT INTO public.items (id, org_id, code, name) VALUES
  ('52070207-bf00-0000-0000-0000000002f1', '52070207-bf00-0000-0000-0000000000a1', 'FILM', 'Film'),
  ('52070207-bf00-0000-0000-0000000001a1', '52070207-bf00-0000-0000-0000000000a1', 'FG-A', 'Bag A');
INSERT INTO public.products (id, org_id, code, name, base_uom_id, valuation_method, is_stockable)
SELECT '52070207-bf00-0000-0000-0000000002f1', '52070207-bf00-0000-0000-0000000000a1', 'FILM', 'Film',
       (SELECT id FROM public.uoms WHERE code = 'KG' AND org_id IS NULL), 'Weighted Average', true;
INSERT INTO public.manufacturing_orders (id, org_id, order_number, item_id, quantity, status) VALUES
  ('52070207-bf00-0000-0000-0000000003a1', '52070207-bf00-0000-0000-0000000000a1', 'PR207BF-A', '52070207-bf00-0000-0000-0000000001a1', 100, 'in_progress'),
  ('52070207-bf00-0000-0000-0000000003b1', '52070207-bf00-0000-0000-0000000000a1', 'PR207BF-B', '52070207-bf00-0000-0000-0000000001a1', 100, 'in_progress');
ALTER TABLE public.work_orders DISABLE TRIGGER USER;
INSERT INTO public.work_orders (id, org_id, mo_id, work_center_id, work_order_number, operation_sequence, operation_name, planned_quantity, status)
SELECT ('52070207-bf00-0000-0000-0000000004' || substr(m.id::text, 35, 2))::uuid, m.org_id, m.id, '52070207-bf00-0000-0000-0000000000d1',
       m.order_number || '-WO10', 10, 'Extrude', m.quantity, 'IN_PROGRESS'
FROM public.manufacturing_orders m WHERE m.org_id = '52070207-bf00-0000-0000-0000000000a1';
ALTER TABLE public.work_orders ENABLE TRIGGER USER;
-- Two WIP periods of order A (Codex P2, cross-period): K1 was posted in the first, K2 in the second.
INSERT INTO public.stage_wip_log (id, org_id, mo_id, stage_id, period_start, period_end) VALUES
  ('52070207-bf00-0000-0000-000000000701', '52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000003a1',
   '52070207-bf00-0000-0000-0000000000e1', CURRENT_DATE - 10, CURRENT_DATE - 3),
  ('52070207-bf00-0000-0000-000000000702', '52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000003a1',
   '52070207-bf00-0000-0000-0000000000e1', CURRENT_DATE - 2, CURRENT_DATE + 5);
INSERT INTO public.material_consumption (id, org_id, work_order_id, mo_id, item_id, product_id, stage_id, warehouse_id,
  consumed_quantity, unit_cost, total_cost, consumption_type, status, consumption_date, created_by) VALUES
  ('52070207-bf00-0000-0000-000000000501', '52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000004a1',
   '52070207-bf00-0000-0000-0000000003a1', '52070207-bf00-0000-0000-0000000002f1', '52070207-bf00-0000-0000-0000000002f1',
   '52070207-bf00-0000-0000-0000000000e1', '52070207-bf00-0000-0000-0000000000f1', 2.5, 2, 5, 'MANUAL', 'POSTED',
   (CURRENT_DATE - 3)::timestamptz + interval '10 hours', '52070207-bf00-0000-0000-000000000a05'),
  ('52070207-bf00-0000-0000-000000000502', '52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000004a1',
   '52070207-bf00-0000-0000-0000000003a1', '52070207-bf00-0000-0000-0000000002f1', '52070207-bf00-0000-0000-0000000002f1',
   '52070207-bf00-0000-0000-0000000000e1', '52070207-bf00-0000-0000-0000000000f1', 1.5, 2, 3, 'MANUAL', 'POSTED',
   (CURRENT_DATE - 2)::timestamptz + interval '10 hours', '52070207-bf00-0000-0000-000000000a05'),
  ('52070207-bf00-0000-0000-000000000503', '52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000004b1',
   '52070207-bf00-0000-0000-0000000003b1', '52070207-bf00-0000-0000-0000000002f1', '52070207-bf00-0000-0000-0000000002f1',
   NULL, '52070207-bf00-0000-0000-0000000000f1', 4, 2, 8, 'BACKFLUSH', 'POSTED',
   now() - interval '5 days', '52070207-bf00-0000-0000-000000000a05'),
  ('52070207-bf00-0000-0000-000000000504', '52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000004a1',
   '52070207-bf00-0000-0000-0000000003a1', '52070207-bf00-0000-0000-0000000002f1', '52070207-bf00-0000-0000-0000000002f1',
   '52070207-bf00-0000-0000-0000000000e1', '52070207-bf00-0000-0000-0000000000f1', 9, 2, 18, 'MANUAL', 'PENDING',
   now() - interval '1 day', '52070207-bf00-0000-0000-000000000a05'),
  ('52070207-bf00-0000-0000-000000000505', '52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000004a1',
   '52070207-bf00-0000-0000-0000000003a1', '52070207-bf00-0000-0000-0000000002f1', '52070207-bf00-0000-0000-0000000002f1',
   '52070207-bf00-0000-0000-0000000000e1', '52070207-bf00-0000-0000-0000000000f1', 7, 2, 14, 'MANUAL', 'REVERSED',
   now() - interval '1 day', '52070207-bf00-0000-0000-000000000a05');
COMMIT;
DO $seeded$ BEGIN RAISE NOTICE 'MATERIAL_BACKFLUSH_207_BACKFILL_SEEDED'; END $seeded$;
