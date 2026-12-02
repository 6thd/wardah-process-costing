-- Acceptance for the Migration 207 backfill (Codex P1 on PR #339). Runs on a database seeded with
-- acceptance_207_backfill_seed.sql BEFORE 207, then migrated through 207. Proves, as the table owner:
--   1. posted manual issues with a stage, product and warehouse are in the issue ledger once each, on their
--      key, with their quantity, value, warehouse, author and date, in posting order, and nothing else is;
--   2. 207 moved no stock and wrote no WIP for them (M192 already did);
--   3. the settlement sees them (net of the key), and the conditions the return RPC requires hold;
--   4. posted consumption it could not carry is reported for its order and stage, and nothing for the other;
--   5. a manual issue posted after 207 is captured by the trigger on the same key.
-- Rolled back at the end.
BEGIN;
DO $backfill$
DECLARE
  v_key uuid;
  v_n bigint;
BEGIN
  v_key := wardah_internal.mfg_issue_key_id_207('52070207-bf00-0000-0000-0000000003a1',
             '52070207-bf00-0000-0000-0000000000e1', '52070207-bf00-0000-0000-0000000002f1');
  IF v_key IS NULL THEN
    RAISE EXCEPTION 'PR207BF_KEY_MISSING';
  END IF;
  -- 1.
  SELECT count(*) INTO v_n FROM wardah_internal.mfg_issue_movements_207 m
  JOIN public.material_consumption c ON c.id = m.material_consumption_id
  WHERE m.key_id = v_key AND m.kind = 'manual' AND m.quantity = c.consumed_quantity AND m.stock_quantity = c.consumed_quantity
    AND m.equivalence_factor = 1 AND m.value = c.total_cost AND m.warehouse_id = c.warehouse_id
    AND m.stock_product_id = c.product_id AND m.created_by = c.created_by AND m.posting_date = c.consumption_date::date
    AND m.substitute_id IS NULL AND m.stock_result IS NULL AND m.record_id IS NULL
    AND m.reason = 'posted before 207'
    AND c.id IN ('52070207-bf00-0000-0000-000000000501', '52070207-bf00-0000-0000-000000000502');
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'PR207BF_CARRIED: % of 2 posted manual issues carried exactly', v_n;
  END IF;
  IF (SELECT material_consumption_id FROM wardah_internal.mfg_issue_movements_207 WHERE key_id = v_key ORDER BY seq LIMIT 1)
     <> '52070207-bf00-0000-0000-000000000501' THEN
    RAISE EXCEPTION 'PR207BF_ORDER';
  END IF;
  -- Codex P2 (cross-period): each carried issue names the WIP log of its own posting period.
  IF (SELECT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207
      WHERE material_consumption_id = '52070207-bf00-0000-0000-000000000501') IS DISTINCT FROM '52070207-bf00-0000-0000-000000000701'
     OR (SELECT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207
         WHERE material_consumption_id = '52070207-bf00-0000-0000-000000000502') IS DISTINCT FROM '52070207-bf00-0000-0000-000000000702' THEN
    RAISE EXCEPTION 'PR207BF_WIP_LOG';
  END IF;
  IF EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 WHERE material_consumption_id IN
               ('52070207-bf00-0000-0000-000000000503', '52070207-bf00-0000-0000-000000000504',
                '52070207-bf00-0000-0000-000000000505'))
     OR (SELECT count(*) FROM wardah_internal.mfg_issue_movements_207 WHERE org_id = '52070207-bf00-0000-0000-0000000000a1') <> 2
     OR (SELECT count(*) FROM wardah_internal.mfg_issue_keys_207 WHERE org_id = '52070207-bf00-0000-0000-0000000000a1') <> 1 THEN
    RAISE EXCEPTION 'PR207BF_OVER_CARRIED';
  END IF;
  -- 2.
  IF EXISTS (SELECT 1 FROM public.stock_ledger_entries WHERE org_id = '52070207-bf00-0000-0000-0000000000a1')
     OR EXISTS (SELECT 1 FROM public.bins WHERE org_id = '52070207-bf00-0000-0000-0000000000a1')
     OR EXISTS (SELECT 1 FROM public.stage_wip_log WHERE org_id = '52070207-bf00-0000-0000-0000000000a1'
                AND COALESCE(cost_material, 0) <> 0) THEN
    RAISE EXCEPTION 'PR207BF_MOVED_STOCK_OR_WIP';
  END IF;
  -- 3.
  IF wardah_internal.mfg_issue_net_207(v_key) <> 4 THEN
    RAISE EXCEPTION 'PR207BF_NET: %', wardah_internal.mfg_issue_net_207(v_key);
  END IF;
  IF (SELECT count(*) FROM public.material_consumption c
      JOIN wardah_internal.mfg_issue_movements_207 m ON m.material_consumption_id = c.id AND m.kind = 'manual'
      WHERE c.id IN ('52070207-bf00-0000-0000-000000000501', '52070207-bf00-0000-0000-000000000502')
        AND c.status = 'POSTED') <> 2 THEN
    RAISE EXCEPTION 'PR207BF_NOT_RETURNABLE';
  END IF;
  -- 4.
  IF wardah_internal.mfg_issue_unreconciled_207('52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000003b1',
       '52070207-bf00-0000-0000-0000000000e1', ARRAY['52070207-bf00-0000-0000-0000000002f1'::uuid]) <> 1
     OR wardah_internal.mfg_issue_unreconciled_207('52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000003a1',
       '52070207-bf00-0000-0000-0000000000e1', ARRAY['52070207-bf00-0000-0000-0000000002f1'::uuid]) <> 0 THEN
    RAISE EXCEPTION 'PR207BF_UNRECONCILED';
  END IF;
  -- 5.
  INSERT INTO public.material_consumption (org_id, work_order_id, mo_id, item_id, product_id, stage_id, warehouse_id,
    consumed_quantity, unit_cost, total_cost, consumption_type, status, created_by)
  VALUES ('52070207-bf00-0000-0000-0000000000a1', '52070207-bf00-0000-0000-0000000004a1', '52070207-bf00-0000-0000-0000000003a1',
    '52070207-bf00-0000-0000-0000000002f1', '52070207-bf00-0000-0000-0000000002f1', '52070207-bf00-0000-0000-0000000000e1',
    '52070207-bf00-0000-0000-0000000000f1', 1, 2, 2, 'MANUAL', 'POSTED', '52070207-bf00-0000-0000-000000000a05');
  IF wardah_internal.mfg_issue_net_207(v_key) <> 5
     OR (SELECT stage_wip_log_id FROM wardah_internal.mfg_issue_movements_207 WHERE key_id = v_key ORDER BY seq DESC LIMIT 1)
        IS DISTINCT FROM '52070207-bf00-0000-0000-000000000702' THEN
    RAISE EXCEPTION 'PR207BF_TRIGGER_AFTER_BACKFILL';
  END IF;
  RAISE NOTICE 'MATERIAL_BACKFLUSH_207_BACKFILL_OK';
END
$backfill$;
ROLLBACK;
