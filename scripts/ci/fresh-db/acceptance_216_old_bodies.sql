-- Generated test data for the M216 acceptance (do not edit by hand): the exact function bodies of the writers as they
-- were before 214 (era pre_214: the helpers' pre-214 arithmetic, md5 pinned by 214's preflight), the helpers after 214 (era 215) and
-- the five writers as 215 left them (era writers, unchanged from 213 to 215; md5 pinned by 216's preflight). acceptance_216 installs an era inside its
-- rolled-back transaction (pg_temp.era) to write history with the bodies that wrote it, then restores the 216 bodies.
-- Source: a Fresh DB through 213 (pre_214) and through 215 (215), pg_get_functiondef.
CREATE TEMP TABLE t216_bodies (era text, sig text, md5 text, def text, PRIMARY KEY (era, sig));
INSERT INTO t216_bodies VALUES ('pre_214', 'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)', '31fb0f0e73f8a750ce2bc83aaac9aaff', $t216body$CREATE OR REPLACE FUNCTION public.wardah_apply_stock_incoming(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_rate numeric, p_voucher_type text, p_voucher_id uuid, p_voucher_number text, p_posting_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_bin_retry_limit CONSTANT integer := 3;
  v_method text;
  v_prev_qty numeric := 0;
  v_prev_value numeric := 0;
  v_prev_queue jsonb := '[]'::jsonb;
  v_new_qty numeric;
  v_new_value numeric;
  v_new_rate numeric;
  v_new_queue jsonb;
  v_len integer;
  v_prod_qty numeric;
  v_prod_rate numeric;
  v_bin_exists boolean;
  v_bin_retry_count integer := 0;
  v_constraint_name text;
BEGIN
  IF p_warehouse IS NULL OR p_qty IS NULL OR p_qty <= 0 THEN
    RETURN jsonb_build_object('applied', false, 'reason', 'NO_WAREHOUSE_OR_QTY');
  END IF;

  IF p_product IS NULL THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND_OR_WRONG_ORG';
  END IF;

  PERFORM public.wardah_lock_products_for_stock_write(
    p_org,
    ARRAY[p_product]::uuid[]
  );

  SELECT COALESCE(valuation_method, 'Weighted Average')
  INTO v_method
  FROM public.products
  WHERE id = p_product AND org_id = p_org;
  v_method := COALESCE(v_method, 'Weighted Average');

  LOOP
    v_prev_qty := 0;
    v_prev_value := 0;
    v_prev_queue := '[]'::jsonb;

    SELECT actual_qty, stock_value, stock_queue
    INTO v_prev_qty, v_prev_value, v_prev_queue
    FROM public.bins
    WHERE product_id = p_product
      AND warehouse_id = p_warehouse
    FOR UPDATE;

    v_bin_exists := FOUND;
    v_prev_qty := COALESCE(v_prev_qty, 0);
    v_prev_value := COALESCE(v_prev_value, 0);
    v_prev_queue := COALESCE(v_prev_queue, '[]'::jsonb);

    v_new_qty := v_prev_qty + p_qty;
    v_new_value := v_prev_value + (p_qty * p_rate);
    v_new_queue := v_prev_queue
      || jsonb_build_array(jsonb_build_object('qty', p_qty, 'rate', p_rate));

    IF v_method = 'FIFO' THEN
      v_new_rate := COALESCE((v_new_queue -> 0 ->> 'rate')::numeric, p_rate);
    ELSIF v_method = 'LIFO' THEN
      v_len := jsonb_array_length(v_new_queue);
      v_new_rate := COALESCE((v_new_queue -> (v_len - 1) ->> 'rate')::numeric, p_rate);
    ELSE
      v_new_rate := CASE WHEN v_new_qty > 0 THEN v_new_value / v_new_qty ELSE 0 END;
      v_new_queue := jsonb_build_array(
        jsonb_build_object('qty', v_new_qty, 'rate', v_new_rate)
      );
    END IF;

    IF v_bin_exists THEN
      INSERT INTO public.stock_ledger_entries (
        voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
        posting_date, actual_qty, qty_after_transaction, incoming_rate,
        valuation_rate, stock_value, stock_value_difference, stock_queue,
        docstatus, org_id, created_by
      ) VALUES (
        p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
        wardah_internal.org_posting_date_212(p_org, p_posting_date), p_qty, v_new_qty, p_rate,
        v_new_rate, v_new_value, p_qty * p_rate, v_new_queue,
        1, p_org, auth.uid()
      );

      UPDATE public.bins
      SET actual_qty = v_new_qty,
          valuation_rate = v_new_rate,
          stock_value = v_new_value,
          stock_queue = v_new_queue,
          updated_at = now()
      WHERE product_id = p_product
        AND warehouse_id = p_warehouse;
      EXIT;
    END IF;

    BEGIN
      INSERT INTO public.stock_ledger_entries (
        voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
        posting_date, actual_qty, qty_after_transaction, incoming_rate,
        valuation_rate, stock_value, stock_value_difference, stock_queue,
        docstatus, org_id, created_by
      ) VALUES (
        p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
        wardah_internal.org_posting_date_212(p_org, p_posting_date), p_qty, v_new_qty, p_rate,
        v_new_rate, v_new_value, p_qty * p_rate, v_new_queue,
        1, p_org, auth.uid()
      );

      INSERT INTO public.bins (
        org_id, product_id, warehouse_id, actual_qty, valuation_rate,
        stock_value, stock_queue, updated_at
      ) VALUES (
        p_org, p_product, p_warehouse, v_new_qty, v_new_rate,
        v_new_value, v_new_queue, now()
      );
      EXIT;
    EXCEPTION
      WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS v_constraint_name = CONSTRAINT_NAME;
        IF v_constraint_name IS DISTINCT FROM 'idx_bins_product_warehouse' THEN
          RAISE;
        END IF;
        v_bin_retry_count := v_bin_retry_count + 1;
        IF v_bin_retry_count >= c_bin_retry_limit THEN
          RAISE;
        END IF;
    END;
  END LOOP;

  SELECT COALESCE(SUM(actual_qty), 0),
         CASE
           WHEN COALESCE(SUM(actual_qty), 0) > 0
             THEN SUM(stock_value) / SUM(actual_qty)
           ELSE NULL
         END
  INTO v_prod_qty, v_prod_rate
  FROM public.bins
  WHERE product_id = p_product
    AND org_id = p_org;

  UPDATE public.products
  SET stock_quantity = v_prod_qty,
      cost_price = COALESCE(v_prod_rate, cost_price),
      updated_at = now()
  WHERE id = p_product AND org_id = p_org;

  RETURN jsonb_build_object(
    'applied', true,
    'new_qty', v_new_qty,
    'new_rate', round(v_new_rate, 6),
    'new_value', round(v_new_value, 6),
    'method', v_method,
    'product_synced', jsonb_build_object(
      'stock_quantity', v_prod_qty,
      'cost_price', round(COALESCE(v_prod_rate, 0), 6)
    )
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('pre_214', 'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)', 'd546f42c9018c6d4e17f42188226bf27', $t216body$CREATE OR REPLACE FUNCTION public.wardah_apply_stock_incoming(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_rate numeric, p_voucher_type text, p_voucher_id uuid, p_voucher_number text, p_posting_date date, p_source_line_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  c_bin_retry_limit CONSTANT integer := 3;
  v_method text;
  v_prev_qty numeric := 0;
  v_prev_value numeric := 0;
  v_prev_queue jsonb := '[]'::jsonb;
  v_new_qty numeric;
  v_new_value numeric;
  v_new_rate numeric;
  v_new_queue jsonb;
  v_len integer;
  v_prod_qty numeric;
  v_prod_rate numeric;
  v_bin_exists boolean;
  v_bin_retry_count integer := 0;
  v_constraint_name text;
BEGIN
  IF p_warehouse IS NULL OR p_qty IS NULL OR p_qty <= 0 THEN
    RETURN jsonb_build_object('applied', false, 'reason', 'NO_WAREHOUSE_OR_QTY');
  END IF;

  IF lower(btrim(COALESCE(p_voucher_type, ''))) = 'stock adjustment' THEN
    IF p_source_line_id IS NULL THEN
      RAISE EXCEPTION 'STOCK_SOURCE_LINE_REQUIRED';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.stock_adjustment_items sai
      JOIN public.stock_adjustments sa ON sa.id = sai.adjustment_id
      WHERE sai.id = p_source_line_id
        AND sai.adjustment_id = p_voucher_id
        AND sai.organization_id = p_org
        AND sai.product_id = p_product
        AND COALESCE(sai.warehouse_id, sa.warehouse_id) = p_warehouse
        AND COALESCE(sa.org_id, sa.organization_id) = p_org
    ) THEN
      RAISE EXCEPTION 'STOCK_SOURCE_LINE_MISMATCH';
    END IF;
  END IF;

  IF p_product IS NULL THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND_OR_WRONG_ORG';
  END IF;

  PERFORM public.wardah_lock_products_for_stock_write(
    p_org,
    ARRAY[p_product]::uuid[]
  );

  SELECT COALESCE(valuation_method, 'Weighted Average')
  INTO v_method
  FROM public.products
  WHERE id = p_product AND org_id = p_org;
  v_method := COALESCE(v_method, 'Weighted Average');

  LOOP
    v_prev_qty := 0;
    v_prev_value := 0;
    v_prev_queue := '[]'::jsonb;

    SELECT actual_qty, stock_value, stock_queue
    INTO v_prev_qty, v_prev_value, v_prev_queue
    FROM public.bins
    WHERE product_id = p_product
      AND warehouse_id = p_warehouse
    FOR UPDATE;

    v_bin_exists := FOUND;
    v_prev_qty := COALESCE(v_prev_qty, 0);
    v_prev_value := COALESCE(v_prev_value, 0);
    v_prev_queue := COALESCE(v_prev_queue, '[]'::jsonb);

    v_new_qty := v_prev_qty + p_qty;
    v_new_value := v_prev_value + (p_qty * p_rate);
    v_new_queue := v_prev_queue
      || jsonb_build_array(jsonb_build_object('qty', p_qty, 'rate', p_rate));

    IF v_method = 'FIFO' THEN
      v_new_rate := COALESCE((v_new_queue -> 0 ->> 'rate')::numeric, p_rate);
    ELSIF v_method = 'LIFO' THEN
      v_len := jsonb_array_length(v_new_queue);
      v_new_rate := COALESCE((v_new_queue -> (v_len - 1) ->> 'rate')::numeric, p_rate);
    ELSE
      v_new_rate := CASE WHEN v_new_qty > 0 THEN v_new_value / v_new_qty ELSE 0 END;
      v_new_queue := jsonb_build_array(
        jsonb_build_object('qty', v_new_qty, 'rate', v_new_rate)
      );
    END IF;

    IF v_bin_exists THEN
      INSERT INTO public.stock_ledger_entries (
        voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
        posting_date, actual_qty, qty_after_transaction, incoming_rate,
        valuation_rate, stock_value, stock_value_difference, stock_queue,
        docstatus, org_id, created_by, source_line_id
      ) VALUES (
        p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
        wardah_internal.org_posting_date_212(p_org, p_posting_date), p_qty, v_new_qty, p_rate,
        v_new_rate, v_new_value, p_qty * p_rate, v_new_queue,
        1, p_org, auth.uid(), p_source_line_id
      );

      UPDATE public.bins
      SET actual_qty = v_new_qty,
          valuation_rate = v_new_rate,
          stock_value = v_new_value,
          stock_queue = v_new_queue,
          updated_at = now()
      WHERE product_id = p_product
        AND warehouse_id = p_warehouse;
      EXIT;
    END IF;

    BEGIN
      INSERT INTO public.stock_ledger_entries (
        voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
        posting_date, actual_qty, qty_after_transaction, incoming_rate,
        valuation_rate, stock_value, stock_value_difference, stock_queue,
        docstatus, org_id, created_by, source_line_id
      ) VALUES (
        p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
        wardah_internal.org_posting_date_212(p_org, p_posting_date), p_qty, v_new_qty, p_rate,
        v_new_rate, v_new_value, p_qty * p_rate, v_new_queue,
        1, p_org, auth.uid(), p_source_line_id
      );

      INSERT INTO public.bins (
        org_id, product_id, warehouse_id, actual_qty, valuation_rate,
        stock_value, stock_queue, updated_at
      ) VALUES (
        p_org, p_product, p_warehouse, v_new_qty, v_new_rate,
        v_new_value, v_new_queue, now()
      );
      EXIT;
    EXCEPTION
      WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS v_constraint_name = CONSTRAINT_NAME;
        IF v_constraint_name IS DISTINCT FROM 'idx_bins_product_warehouse' THEN
          RAISE;
        END IF;
        v_bin_retry_count := v_bin_retry_count + 1;
        IF v_bin_retry_count >= c_bin_retry_limit THEN
          RAISE;
        END IF;
    END;
  END LOOP;

  SELECT COALESCE(SUM(actual_qty), 0),
         CASE
           WHEN COALESCE(SUM(actual_qty), 0) > 0
             THEN SUM(stock_value) / SUM(actual_qty)
           ELSE NULL
         END
  INTO v_prod_qty, v_prod_rate
  FROM public.bins
  WHERE product_id = p_product
    AND org_id = p_org;

  UPDATE public.products
  SET stock_quantity = v_prod_qty,
      cost_price = COALESCE(v_prod_rate, cost_price),
      updated_at = now()
  WHERE id = p_product AND org_id = p_org;

  RETURN jsonb_build_object(
    'applied', true,
    'new_qty', v_new_qty,
    'new_rate', round(v_new_rate, 6),
    'new_value', round(v_new_value, 6),
    'method', v_method,
    'source_line_id', p_source_line_id,
    'product_synced', jsonb_build_object(
      'stock_quantity', v_prod_qty,
      'cost_price', round(COALESCE(v_prod_rate, 0), 6)
    )
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('pre_214', 'public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)', '952a6211a8dd7c77f499c2d8128666b7', $t216body$CREATE OR REPLACE FUNCTION public.wardah_apply_stock_outgoing(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_voucher_type text, p_voucher_id uuid, p_voucher_number text, p_posting_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_method text;
  v_prev_qty numeric;
  v_prev_value numeric;
  v_prev_queue jsonb;
  v_new_qty numeric;
  v_new_value numeric;
  v_new_rate numeric;
  v_new_queue jsonb;
  v_remaining numeric;
  v_take numeric;
  v_batch_qty numeric;
  v_batch_rate numeric;
  v_cogs numeric := 0;
  v_idx integer;
  v_len integer;
  v_prod_qty numeric;
  v_prod_value numeric;
  v_prod_rate numeric;
  v_total_on_hand numeric;
  v_other_mo_reserved numeric;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org);

  IF p_product IS NULL OR p_warehouse IS NULL OR p_qty IS NULL OR p_qty <= 0 THEN
    RAISE EXCEPTION 'INVALID_STOCK_OUT_PARAMETERS';
  END IF;

  SELECT COALESCE(valuation_method::text, 'Weighted Average')
  INTO v_method
  FROM public.products
  WHERE id = p_product AND org_id = p_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND_OR_WRONG_ORG';
  END IF;

  PERFORM public.wardah_lock_products_for_stock_write(
    p_org,
    ARRAY[p_product]::uuid[]
  );

  PERFORM 1
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product
  ORDER BY warehouse_id, id
  FOR UPDATE;

  SELECT COALESCE(SUM(actual_qty), 0)
  INTO v_total_on_hand
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product;

  SELECT COALESCE(SUM(GREATEST(
    quantity_reserved - COALESCE(quantity_consumed, 0) - COALESCE(quantity_released, 0),
    0
  )), 0)
  INTO v_other_mo_reserved
  FROM public.material_reservations
  WHERE org_id = p_org
    AND product_id = p_product
    AND status = 'reserved'
    AND NOT (
      lower(COALESCE(p_voucher_type, '')) = 'material consumption'
      AND p_voucher_id IS NOT NULL
      AND mo_id = p_voucher_id
    );

  IF v_total_on_hand - p_qty < v_other_mo_reserved THEN
    RAISE EXCEPTION
      'INSUFFICIENT_UNRESERVED_STOCK: on_hand=%, protected_mo=%, requested=%',
      v_total_on_hand, v_other_mo_reserved, p_qty;
  END IF;

  SELECT COALESCE(actual_qty, 0), COALESCE(stock_value, 0),
         COALESCE(stock_queue, '[]'::jsonb)
  INTO v_prev_qty, v_prev_value, v_prev_queue
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product AND warehouse_id = p_warehouse
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BIN_NOT_FOUND';
  END IF;
  IF v_prev_qty < p_qty THEN
    RAISE EXCEPTION 'INSUFFICIENT_STOCK: available=%, required=%', v_prev_qty, p_qty;
  END IF;

  v_new_qty := v_prev_qty - p_qty;
  v_new_queue := v_prev_queue;

  IF v_method IN ('FIFO', 'LIFO') AND jsonb_array_length(v_new_queue) > 0 THEN
    v_remaining := p_qty;
    WHILE v_remaining > 0 LOOP
      v_len := jsonb_array_length(v_new_queue);
      IF v_len = 0 THEN
        RAISE EXCEPTION 'STOCK_QUEUE_INSUFFICIENT';
      END IF;
      v_idx := CASE WHEN v_method = 'FIFO' THEN 0 ELSE v_len - 1 END;
      v_batch_qty := COALESCE((v_new_queue -> v_idx ->> 'qty')::numeric, 0);
      v_batch_rate := COALESCE((v_new_queue -> v_idx ->> 'rate')::numeric, 0);
      IF v_batch_qty <= 0 THEN
        v_new_queue := v_new_queue - v_idx;
        CONTINUE;
      END IF;
      v_take := LEAST(v_remaining, v_batch_qty);
      v_cogs := v_cogs + (v_take * v_batch_rate);
      v_remaining := v_remaining - v_take;
      IF v_take = v_batch_qty THEN
        v_new_queue := v_new_queue - v_idx;
      ELSE
        v_new_queue := jsonb_set(
          v_new_queue,
          ARRAY[v_idx::text, 'qty'],
          to_jsonb(v_batch_qty - v_take),
          false
        );
      END IF;
    END LOOP;
    v_new_value := GREATEST(v_prev_value - v_cogs, 0);
    IF v_new_qty = 0 THEN
      v_new_rate := 0;
      v_new_queue := '[]'::jsonb;
    ELSE
      v_len := jsonb_array_length(v_new_queue);
      v_idx := CASE WHEN v_method = 'FIFO' THEN 0 ELSE v_len - 1 END;
      v_new_rate := COALESCE((v_new_queue -> v_idx ->> 'rate')::numeric, 0);
    END IF;
  ELSE
    v_batch_rate := CASE WHEN v_prev_qty > 0 THEN v_prev_value / v_prev_qty ELSE 0 END;
    v_cogs := p_qty * v_batch_rate;
    v_new_value := GREATEST(v_prev_value - v_cogs, 0);
    v_new_rate := CASE WHEN v_new_qty > 0 THEN v_new_value / v_new_qty ELSE 0 END;
    v_new_queue := CASE WHEN v_new_qty > 0
      THEN jsonb_build_array(jsonb_build_object('qty', v_new_qty, 'rate', v_new_rate))
      ELSE '[]'::jsonb END;
  END IF;

  INSERT INTO public.stock_ledger_entries (
    voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
    posting_date, actual_qty, qty_after_transaction, outgoing_rate,
    valuation_rate, stock_value, stock_value_difference, stock_queue,
    is_cancelled, docstatus, org_id, created_by
  ) VALUES (
    p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
    wardah_internal.org_posting_date_212(p_org, p_posting_date), -p_qty, v_new_qty,
    CASE WHEN p_qty > 0 THEN v_cogs / p_qty ELSE 0 END,
    v_new_rate, v_new_value, -v_cogs, v_new_queue,
    false, 1, p_org, auth.uid()
  );

  UPDATE public.bins
  SET actual_qty = v_new_qty,
      valuation_rate = v_new_rate,
      stock_value = v_new_value,
      stock_queue = v_new_queue,
      updated_at = now()
  WHERE org_id = p_org AND product_id = p_product AND warehouse_id = p_warehouse;

  SELECT COALESCE(SUM(actual_qty), 0), COALESCE(SUM(stock_value), 0)
  INTO v_prod_qty, v_prod_value
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product;
  v_prod_rate := CASE WHEN v_prod_qty > 0 THEN v_prod_value / v_prod_qty ELSE 0 END;

  UPDATE public.products
  SET stock_quantity = v_prod_qty,
      stock_value = v_prod_value,
      cost_price = CASE WHEN v_prod_qty > 0 THEN v_prod_rate ELSE cost_price END,
      updated_at = now()
  WHERE id = p_product AND org_id = p_org;

  RETURN jsonb_build_object(
    'applied', true,
    'new_qty', v_new_qty,
    'new_rate', round(v_new_rate, 6),
    'new_value', round(v_new_value, 6),
    'cogs', round(v_cogs, 6),
    'method', v_method
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('pre_214', 'public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)', '01a5b618ac2dcbfc9293c851611a13d2', $t216body$CREATE OR REPLACE FUNCTION public.wardah_apply_stock_outgoing(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_voucher_type text, p_voucher_id uuid, p_voucher_number text, p_posting_date date, p_source_line_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_method text;
  v_prev_qty numeric;
  v_prev_value numeric;
  v_prev_queue jsonb;
  v_new_qty numeric;
  v_new_value numeric;
  v_new_rate numeric;
  v_new_queue jsonb;
  v_remaining numeric;
  v_take numeric;
  v_batch_qty numeric;
  v_batch_rate numeric;
  v_cogs numeric := 0;
  v_idx integer;
  v_len integer;
  v_prod_qty numeric;
  v_prod_value numeric;
  v_prod_rate numeric;
  v_total_on_hand numeric;
  v_other_mo_reserved numeric;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org);

  IF p_product IS NULL OR p_warehouse IS NULL OR p_qty IS NULL OR p_qty <= 0 THEN
    RAISE EXCEPTION 'INVALID_STOCK_OUT_PARAMETERS';
  END IF;

  IF lower(btrim(COALESCE(p_voucher_type, ''))) = 'stock adjustment' THEN
    IF p_source_line_id IS NULL THEN
      RAISE EXCEPTION 'STOCK_SOURCE_LINE_REQUIRED';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.stock_adjustment_items sai
      JOIN public.stock_adjustments sa ON sa.id = sai.adjustment_id
      WHERE sai.id = p_source_line_id
        AND sai.adjustment_id = p_voucher_id
        AND sai.organization_id = p_org
        AND sai.product_id = p_product
        AND COALESCE(sai.warehouse_id, sa.warehouse_id) = p_warehouse
        AND COALESCE(sa.org_id, sa.organization_id) = p_org
    ) THEN
      RAISE EXCEPTION 'STOCK_SOURCE_LINE_MISMATCH';
    END IF;
  END IF;

  SELECT COALESCE(valuation_method::text, 'Weighted Average')
  INTO v_method
  FROM public.products
  WHERE id = p_product AND org_id = p_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND_OR_WRONG_ORG';
  END IF;

  PERFORM public.wardah_lock_products_for_stock_write(
    p_org,
    ARRAY[p_product]::uuid[]
  );

  PERFORM 1
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product
  ORDER BY warehouse_id, id
  FOR UPDATE;

  SELECT COALESCE(SUM(actual_qty), 0)
  INTO v_total_on_hand
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product;

  SELECT COALESCE(SUM(GREATEST(
    quantity_reserved
      - COALESCE(quantity_consumed, 0)
      - COALESCE(quantity_released, 0),
    0
  )), 0)
  INTO v_other_mo_reserved
  FROM public.material_reservations
  WHERE org_id = p_org
    AND product_id = p_product
    AND status = 'reserved'
    AND NOT (
      lower(COALESCE(p_voucher_type, '')) = 'material consumption'
      AND p_voucher_id IS NOT NULL
      AND mo_id = p_voucher_id
    );

  IF v_total_on_hand - p_qty < v_other_mo_reserved THEN
    RAISE EXCEPTION
      'INSUFFICIENT_UNRESERVED_STOCK: on_hand=%, protected_mo=%, requested=%',
      v_total_on_hand,
      v_other_mo_reserved,
      p_qty;
  END IF;

  SELECT COALESCE(actual_qty, 0),
         COALESCE(stock_value, 0),
         COALESCE(stock_queue, '[]'::jsonb)
  INTO v_prev_qty, v_prev_value, v_prev_queue
  FROM public.bins
  WHERE org_id = p_org
    AND product_id = p_product
    AND warehouse_id = p_warehouse
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BIN_NOT_FOUND';
  END IF;
  IF v_prev_qty < p_qty THEN
    RAISE EXCEPTION 'INSUFFICIENT_STOCK: available=%, required=%', v_prev_qty, p_qty;
  END IF;

  v_new_qty := v_prev_qty - p_qty;
  v_new_queue := v_prev_queue;

  IF v_method IN ('FIFO', 'LIFO') AND jsonb_array_length(v_new_queue) > 0 THEN
    v_remaining := p_qty;
    WHILE v_remaining > 0 LOOP
      v_len := jsonb_array_length(v_new_queue);
      IF v_len = 0 THEN
        RAISE EXCEPTION 'STOCK_QUEUE_INSUFFICIENT';
      END IF;
      v_idx := CASE WHEN v_method = 'FIFO' THEN 0 ELSE v_len - 1 END;
      v_batch_qty := COALESCE((v_new_queue -> v_idx ->> 'qty')::numeric, 0);
      v_batch_rate := COALESCE((v_new_queue -> v_idx ->> 'rate')::numeric, 0);
      IF v_batch_qty <= 0 THEN
        v_new_queue := v_new_queue - v_idx;
        CONTINUE;
      END IF;
      v_take := LEAST(v_remaining, v_batch_qty);
      v_cogs := v_cogs + (v_take * v_batch_rate);
      v_remaining := v_remaining - v_take;
      IF v_take = v_batch_qty THEN
        v_new_queue := v_new_queue - v_idx;
      ELSE
        v_new_queue := jsonb_set(
          v_new_queue,
          ARRAY[v_idx::text, 'qty'],
          to_jsonb(v_batch_qty - v_take),
          false
        );
      END IF;
    END LOOP;
    v_new_value := GREATEST(v_prev_value - v_cogs, 0);
    IF v_new_qty = 0 THEN
      v_new_rate := 0;
      v_new_queue := '[]'::jsonb;
    ELSE
      v_len := jsonb_array_length(v_new_queue);
      v_idx := CASE WHEN v_method = 'FIFO' THEN 0 ELSE v_len - 1 END;
      v_new_rate := COALESCE((v_new_queue -> v_idx ->> 'rate')::numeric, 0);
    END IF;
  ELSE
    v_batch_rate := CASE WHEN v_prev_qty > 0 THEN v_prev_value / v_prev_qty ELSE 0 END;
    v_cogs := p_qty * v_batch_rate;
    v_new_value := GREATEST(v_prev_value - v_cogs, 0);
    v_new_rate := CASE WHEN v_new_qty > 0 THEN v_new_value / v_new_qty ELSE 0 END;
    v_new_queue := CASE
      WHEN v_new_qty > 0
        THEN jsonb_build_array(jsonb_build_object('qty', v_new_qty, 'rate', v_new_rate))
      ELSE '[]'::jsonb
    END;
  END IF;

  INSERT INTO public.stock_ledger_entries (
    voucher_type,
    voucher_id,
    voucher_number,
    product_id,
    warehouse_id,
    posting_date,
    actual_qty,
    qty_after_transaction,
    outgoing_rate,
    valuation_rate,
    stock_value,
    stock_value_difference,
    stock_queue,
    is_cancelled,
    docstatus,
    org_id,
    created_by,
    source_line_id
  ) VALUES (
    p_voucher_type,
    p_voucher_id,
    p_voucher_number,
    p_product,
    p_warehouse,
    wardah_internal.org_posting_date_212(p_org, p_posting_date),
    -p_qty,
    v_new_qty,
    CASE WHEN p_qty > 0 THEN v_cogs / p_qty ELSE 0 END,
    v_new_rate,
    v_new_value,
    -v_cogs,
    v_new_queue,
    false,
    1,
    p_org,
    auth.uid(),
    p_source_line_id
  );

  UPDATE public.bins
  SET actual_qty = v_new_qty,
      valuation_rate = v_new_rate,
      stock_value = v_new_value,
      stock_queue = v_new_queue,
      updated_at = now()
  WHERE org_id = p_org
    AND product_id = p_product
    AND warehouse_id = p_warehouse;

  SELECT COALESCE(SUM(actual_qty), 0),
         COALESCE(SUM(stock_value), 0)
  INTO v_prod_qty, v_prod_value
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product;
  v_prod_rate := CASE WHEN v_prod_qty > 0 THEN v_prod_value / v_prod_qty ELSE 0 END;

  UPDATE public.products
  SET stock_quantity = v_prod_qty,
      stock_value = v_prod_value,
      cost_price = CASE WHEN v_prod_qty > 0 THEN v_prod_rate ELSE cost_price END,
      updated_at = now()
  WHERE id = p_product AND org_id = p_org;

  RETURN jsonb_build_object(
    'applied', true,
    'new_qty', v_new_qty,
    'new_rate', round(v_new_rate, 6),
    'new_value', round(v_new_value, 6),
    'cogs', round(v_cogs, 6),
    'method', v_method,
    'source_line_id', p_source_line_id
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('215', 'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)', 'aa7382e473eb52ea6c81d6914dd2e55c', $t216body$CREATE OR REPLACE FUNCTION public.wardah_apply_stock_incoming(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_rate numeric, p_voucher_type text, p_voucher_id uuid, p_voucher_number text, p_posting_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_bin_retry_limit CONSTANT integer := 3;
  v_method text;
  v_prev_qty numeric := 0;
  v_prev_value numeric := 0;
  v_prev_queue jsonb := '[]'::jsonb;
  v_new_qty numeric;
  v_new_value numeric;
  v_svd numeric;
  v_new_rate numeric;
  v_new_queue jsonb;
  v_len integer;
  v_prod_qty numeric;
  v_prod_rate numeric;
  v_bin_exists boolean;
  v_bin_retry_count integer := 0;
  v_constraint_name text;
BEGIN
  IF p_warehouse IS NULL OR p_qty IS NULL OR p_qty <= 0 THEN
    RETURN jsonb_build_object('applied', false, 'reason', 'NO_WAREHOUSE_OR_QTY');
  END IF;

  IF p_product IS NULL THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND_OR_WRONG_ORG';
  END IF;

  PERFORM public.wardah_lock_products_for_stock_write(
    p_org,
    ARRAY[p_product]::uuid[]
  );

  SELECT COALESCE(valuation_method, 'Weighted Average')
  INTO v_method
  FROM public.products
  WHERE id = p_product AND org_id = p_org;
  v_method := COALESCE(v_method, 'Weighted Average');

  LOOP
    v_prev_qty := 0;
    v_prev_value := 0;
    v_prev_queue := '[]'::jsonb;

    SELECT actual_qty, stock_value, stock_queue
    INTO v_prev_qty, v_prev_value, v_prev_queue
    FROM public.bins
    WHERE product_id = p_product
      AND warehouse_id = p_warehouse
    FOR UPDATE;

    v_bin_exists := FOUND;
    v_prev_qty := COALESCE(v_prev_qty, 0);
    v_prev_value := COALESCE(v_prev_value, 0);
    v_prev_queue := COALESCE(v_prev_queue, '[]'::jsonb);

    v_new_qty := v_prev_qty + p_qty;
    -- 214 (t2): one stored value per movement; bin = prev + svd.
    v_svd := round(p_qty * p_rate, 4);
    v_new_value := v_prev_value + v_svd;
    v_new_queue := v_prev_queue
      || jsonb_build_array(jsonb_build_object('qty', p_qty, 'rate', p_rate));

    IF v_method = 'FIFO' THEN
      v_new_rate := COALESCE((v_new_queue -> 0 ->> 'rate')::numeric, p_rate);
    ELSIF v_method = 'LIFO' THEN
      v_len := jsonb_array_length(v_new_queue);
      v_new_rate := COALESCE((v_new_queue -> (v_len - 1) ->> 'rate')::numeric, p_rate);
    ELSE
      v_new_rate := CASE WHEN v_new_qty > 0 THEN v_new_value / v_new_qty ELSE 0 END;
      v_new_queue := jsonb_build_array(
        jsonb_build_object('qty', v_new_qty, 'rate', v_new_rate)
      );
    END IF;

    IF v_bin_exists THEN
      INSERT INTO public.stock_ledger_entries (
        voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
        posting_date, actual_qty, qty_after_transaction, incoming_rate,
        valuation_rate, stock_value, stock_value_difference, stock_queue,
        docstatus, org_id, created_by
      ) VALUES (
        p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
        wardah_internal.org_posting_date_212(p_org, p_posting_date), p_qty, v_new_qty, p_rate,
        v_new_rate, v_new_value, v_svd, v_new_queue,
        1, p_org, auth.uid()
      );

      UPDATE public.bins
      SET actual_qty = v_new_qty,
          valuation_rate = v_new_rate,
          stock_value = v_new_value,
          stock_queue = v_new_queue,
          updated_at = now()
      WHERE product_id = p_product
        AND warehouse_id = p_warehouse;
      EXIT;
    END IF;

    BEGIN
      INSERT INTO public.stock_ledger_entries (
        voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
        posting_date, actual_qty, qty_after_transaction, incoming_rate,
        valuation_rate, stock_value, stock_value_difference, stock_queue,
        docstatus, org_id, created_by
      ) VALUES (
        p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
        wardah_internal.org_posting_date_212(p_org, p_posting_date), p_qty, v_new_qty, p_rate,
        v_new_rate, v_new_value, v_svd, v_new_queue,
        1, p_org, auth.uid()
      );

      INSERT INTO public.bins (
        org_id, product_id, warehouse_id, actual_qty, valuation_rate,
        stock_value, stock_queue, updated_at
      ) VALUES (
        p_org, p_product, p_warehouse, v_new_qty, v_new_rate,
        v_new_value, v_new_queue, now()
      );
      EXIT;
    EXCEPTION
      WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS v_constraint_name = CONSTRAINT_NAME;
        IF v_constraint_name IS DISTINCT FROM 'idx_bins_product_warehouse' THEN
          RAISE;
        END IF;
        v_bin_retry_count := v_bin_retry_count + 1;
        IF v_bin_retry_count >= c_bin_retry_limit THEN
          RAISE;
        END IF;
    END;
  END LOOP;

  SELECT COALESCE(SUM(actual_qty), 0),
         CASE
           WHEN COALESCE(SUM(actual_qty), 0) > 0
             THEN SUM(stock_value) / SUM(actual_qty)
           ELSE NULL
         END
  INTO v_prod_qty, v_prod_rate
  FROM public.bins
  WHERE product_id = p_product
    AND org_id = p_org;

  UPDATE public.products
  SET stock_quantity = v_prod_qty,
      cost_price = COALESCE(v_prod_rate, cost_price),
      updated_at = now()
  WHERE id = p_product AND org_id = p_org;

  RETURN jsonb_build_object(
    'applied', true,
    'new_qty', v_new_qty,
    'new_rate', round(v_new_rate, 6),
    'new_value', round(v_new_value, 6),
    'stock_value_difference', v_svd,
    'method', v_method,
    'product_synced', jsonb_build_object(
      'stock_quantity', v_prod_qty,
      'cost_price', round(COALESCE(v_prod_rate, 0), 6)
    )
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('215', 'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)', '486bd6d079d7a447ec1499d4c5264189', $t216body$CREATE OR REPLACE FUNCTION public.wardah_apply_stock_incoming(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_rate numeric, p_voucher_type text, p_voucher_id uuid, p_voucher_number text, p_posting_date date, p_source_line_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  c_bin_retry_limit CONSTANT integer := 3;
  v_method text;
  v_prev_qty numeric := 0;
  v_prev_value numeric := 0;
  v_prev_queue jsonb := '[]'::jsonb;
  v_new_qty numeric;
  v_new_value numeric;
  v_svd numeric;
  v_new_rate numeric;
  v_new_queue jsonb;
  v_len integer;
  v_prod_qty numeric;
  v_prod_rate numeric;
  v_bin_exists boolean;
  v_bin_retry_count integer := 0;
  v_constraint_name text;
BEGIN
  IF p_warehouse IS NULL OR p_qty IS NULL OR p_qty <= 0 THEN
    RETURN jsonb_build_object('applied', false, 'reason', 'NO_WAREHOUSE_OR_QTY');
  END IF;

  IF lower(btrim(COALESCE(p_voucher_type, ''))) = 'stock adjustment' THEN
    IF p_source_line_id IS NULL THEN
      RAISE EXCEPTION 'STOCK_SOURCE_LINE_REQUIRED';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.stock_adjustment_items sai
      JOIN public.stock_adjustments sa ON sa.id = sai.adjustment_id
      WHERE sai.id = p_source_line_id
        AND sai.adjustment_id = p_voucher_id
        AND sai.organization_id = p_org
        AND sai.product_id = p_product
        AND COALESCE(sai.warehouse_id, sa.warehouse_id) = p_warehouse
        AND COALESCE(sa.org_id, sa.organization_id) = p_org
    ) THEN
      RAISE EXCEPTION 'STOCK_SOURCE_LINE_MISMATCH';
    END IF;
  END IF;

  IF p_product IS NULL THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND_OR_WRONG_ORG';
  END IF;

  PERFORM public.wardah_lock_products_for_stock_write(
    p_org,
    ARRAY[p_product]::uuid[]
  );

  SELECT COALESCE(valuation_method, 'Weighted Average')
  INTO v_method
  FROM public.products
  WHERE id = p_product AND org_id = p_org;
  v_method := COALESCE(v_method, 'Weighted Average');

  LOOP
    v_prev_qty := 0;
    v_prev_value := 0;
    v_prev_queue := '[]'::jsonb;

    SELECT actual_qty, stock_value, stock_queue
    INTO v_prev_qty, v_prev_value, v_prev_queue
    FROM public.bins
    WHERE product_id = p_product
      AND warehouse_id = p_warehouse
    FOR UPDATE;

    v_bin_exists := FOUND;
    v_prev_qty := COALESCE(v_prev_qty, 0);
    v_prev_value := COALESCE(v_prev_value, 0);
    v_prev_queue := COALESCE(v_prev_queue, '[]'::jsonb);

    v_new_qty := v_prev_qty + p_qty;
    -- 214 (t2): one stored value per movement; bin = prev + svd.
    v_svd := round(p_qty * p_rate, 4);
    v_new_value := v_prev_value + v_svd;
    v_new_queue := v_prev_queue
      || jsonb_build_array(jsonb_build_object('qty', p_qty, 'rate', p_rate));

    IF v_method = 'FIFO' THEN
      v_new_rate := COALESCE((v_new_queue -> 0 ->> 'rate')::numeric, p_rate);
    ELSIF v_method = 'LIFO' THEN
      v_len := jsonb_array_length(v_new_queue);
      v_new_rate := COALESCE((v_new_queue -> (v_len - 1) ->> 'rate')::numeric, p_rate);
    ELSE
      v_new_rate := CASE WHEN v_new_qty > 0 THEN v_new_value / v_new_qty ELSE 0 END;
      v_new_queue := jsonb_build_array(
        jsonb_build_object('qty', v_new_qty, 'rate', v_new_rate)
      );
    END IF;

    IF v_bin_exists THEN
      INSERT INTO public.stock_ledger_entries (
        voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
        posting_date, actual_qty, qty_after_transaction, incoming_rate,
        valuation_rate, stock_value, stock_value_difference, stock_queue,
        docstatus, org_id, created_by, source_line_id
      ) VALUES (
        p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
        wardah_internal.org_posting_date_212(p_org, p_posting_date), p_qty, v_new_qty, p_rate,
        v_new_rate, v_new_value, v_svd, v_new_queue,
        1, p_org, auth.uid(), p_source_line_id
      );

      UPDATE public.bins
      SET actual_qty = v_new_qty,
          valuation_rate = v_new_rate,
          stock_value = v_new_value,
          stock_queue = v_new_queue,
          updated_at = now()
      WHERE product_id = p_product
        AND warehouse_id = p_warehouse;
      EXIT;
    END IF;

    BEGIN
      INSERT INTO public.stock_ledger_entries (
        voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
        posting_date, actual_qty, qty_after_transaction, incoming_rate,
        valuation_rate, stock_value, stock_value_difference, stock_queue,
        docstatus, org_id, created_by, source_line_id
      ) VALUES (
        p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
        wardah_internal.org_posting_date_212(p_org, p_posting_date), p_qty, v_new_qty, p_rate,
        v_new_rate, v_new_value, v_svd, v_new_queue,
        1, p_org, auth.uid(), p_source_line_id
      );

      INSERT INTO public.bins (
        org_id, product_id, warehouse_id, actual_qty, valuation_rate,
        stock_value, stock_queue, updated_at
      ) VALUES (
        p_org, p_product, p_warehouse, v_new_qty, v_new_rate,
        v_new_value, v_new_queue, now()
      );
      EXIT;
    EXCEPTION
      WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS v_constraint_name = CONSTRAINT_NAME;
        IF v_constraint_name IS DISTINCT FROM 'idx_bins_product_warehouse' THEN
          RAISE;
        END IF;
        v_bin_retry_count := v_bin_retry_count + 1;
        IF v_bin_retry_count >= c_bin_retry_limit THEN
          RAISE;
        END IF;
    END;
  END LOOP;

  SELECT COALESCE(SUM(actual_qty), 0),
         CASE
           WHEN COALESCE(SUM(actual_qty), 0) > 0
             THEN SUM(stock_value) / SUM(actual_qty)
           ELSE NULL
         END
  INTO v_prod_qty, v_prod_rate
  FROM public.bins
  WHERE product_id = p_product
    AND org_id = p_org;

  UPDATE public.products
  SET stock_quantity = v_prod_qty,
      cost_price = COALESCE(v_prod_rate, cost_price),
      updated_at = now()
  WHERE id = p_product AND org_id = p_org;

  RETURN jsonb_build_object(
    'applied', true,
    'new_qty', v_new_qty,
    'new_rate', round(v_new_rate, 6),
    'new_value', round(v_new_value, 6),
    'stock_value_difference', v_svd,
    'method', v_method,
    'source_line_id', p_source_line_id,
    'product_synced', jsonb_build_object(
      'stock_quantity', v_prod_qty,
      'cost_price', round(COALESCE(v_prod_rate, 0), 6)
    )
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('215', 'public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)', '63f9945ff5e5696313464571a435db03', $t216body$CREATE OR REPLACE FUNCTION public.wardah_apply_stock_outgoing(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_voucher_type text, p_voucher_id uuid, p_voucher_number text, p_posting_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_method text;
  v_prev_qty numeric;
  v_prev_value numeric;
  v_prev_queue jsonb;
  v_new_qty numeric;
  v_new_value numeric;
  v_new_rate numeric;
  v_new_queue jsonb;
  v_remaining numeric;
  v_take numeric;
  v_batch_qty numeric;
  v_batch_rate numeric;
  v_cogs numeric := 0;
  v_svd numeric;
  v_idx integer;
  v_len integer;
  v_prod_qty numeric;
  v_prod_value numeric;
  v_prod_rate numeric;
  v_total_on_hand numeric;
  v_other_mo_reserved numeric;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org);

  IF p_product IS NULL OR p_warehouse IS NULL OR p_qty IS NULL OR p_qty <= 0 THEN
    RAISE EXCEPTION 'INVALID_STOCK_OUT_PARAMETERS';
  END IF;

  SELECT COALESCE(valuation_method::text, 'Weighted Average')
  INTO v_method
  FROM public.products
  WHERE id = p_product AND org_id = p_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND_OR_WRONG_ORG';
  END IF;

  PERFORM public.wardah_lock_products_for_stock_write(
    p_org,
    ARRAY[p_product]::uuid[]
  );

  PERFORM 1
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product
  ORDER BY warehouse_id, id
  FOR UPDATE;

  SELECT COALESCE(SUM(actual_qty), 0)
  INTO v_total_on_hand
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product;

  SELECT COALESCE(SUM(GREATEST(
    quantity_reserved - COALESCE(quantity_consumed, 0) - COALESCE(quantity_released, 0),
    0
  )), 0)
  INTO v_other_mo_reserved
  FROM public.material_reservations
  WHERE org_id = p_org
    AND product_id = p_product
    AND status = 'reserved'
    AND NOT (
      lower(COALESCE(p_voucher_type, '')) = 'material consumption'
      AND p_voucher_id IS NOT NULL
      AND mo_id = p_voucher_id
    );

  IF v_total_on_hand - p_qty < v_other_mo_reserved THEN
    RAISE EXCEPTION
      'INSUFFICIENT_UNRESERVED_STOCK: on_hand=%, protected_mo=%, requested=%',
      v_total_on_hand, v_other_mo_reserved, p_qty;
  END IF;

  SELECT COALESCE(actual_qty, 0), COALESCE(stock_value, 0),
         COALESCE(stock_queue, '[]'::jsonb)
  INTO v_prev_qty, v_prev_value, v_prev_queue
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product AND warehouse_id = p_warehouse
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BIN_NOT_FOUND';
  END IF;
  IF v_prev_qty < p_qty THEN
    RAISE EXCEPTION 'INSUFFICIENT_STOCK: available=%, required=%', v_prev_qty, p_qty;
  END IF;

  v_new_qty := v_prev_qty - p_qty;
  v_new_queue := v_prev_queue;

  IF v_method IN ('FIFO', 'LIFO') AND jsonb_array_length(v_new_queue) > 0 THEN
    v_remaining := p_qty;
    WHILE v_remaining > 0 LOOP
      v_len := jsonb_array_length(v_new_queue);
      IF v_len = 0 THEN
        RAISE EXCEPTION 'STOCK_QUEUE_INSUFFICIENT';
      END IF;
      v_idx := CASE WHEN v_method = 'FIFO' THEN 0 ELSE v_len - 1 END;
      v_batch_qty := COALESCE((v_new_queue -> v_idx ->> 'qty')::numeric, 0);
      v_batch_rate := COALESCE((v_new_queue -> v_idx ->> 'rate')::numeric, 0);
      IF v_batch_qty <= 0 THEN
        v_new_queue := v_new_queue - v_idx;
        CONTINUE;
      END IF;
      v_take := LEAST(v_remaining, v_batch_qty);
      v_cogs := v_cogs + (v_take * v_batch_rate);
      v_remaining := v_remaining - v_take;
      IF v_take = v_batch_qty THEN
        v_new_queue := v_new_queue - v_idx;
      ELSE
        v_new_queue := jsonb_set(
          v_new_queue,
          ARRAY[v_idx::text, 'qty'],
          to_jsonb(v_batch_qty - v_take),
          false
        );
      END IF;
    END LOOP;
    -- 214 (t2): FIFO/LIFO keep their queue cost (the batches taken above, oldest or newest first); only the
    -- stored value is rounded once to 4dp, and the full quantity takes the full value; bin = prev + svd.
    -- A value that would go below zero is not capped silently (review 2026-12-06, item 5).
    IF v_prev_value < 0 OR (v_new_qty > 0 AND round(v_cogs, 4) > v_prev_value) THEN
      RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = format('STOCK_VALUE_NEGATIVE_UNEXPLAINED: value=%s, cost=%s', v_prev_value, round(v_cogs, 4));
    END IF;
    v_svd := CASE WHEN v_new_qty = 0 THEN -v_prev_value ELSE -round(v_cogs, 4) END;
    v_cogs := -v_svd;
    v_new_value := v_prev_value + v_svd;
    IF v_new_qty = 0 THEN
      v_new_rate := 0;
      v_new_queue := '[]'::jsonb;
    ELSE
      v_len := jsonb_array_length(v_new_queue);
      v_idx := CASE WHEN v_method = 'FIFO' THEN 0 ELSE v_len - 1 END;
      v_new_rate := COALESCE((v_new_queue -> v_idx ->> 'rate')::numeric, 0);
    END IF;
  ELSE
    v_batch_rate := CASE WHEN v_prev_qty > 0 THEN v_prev_value / v_prev_qty ELSE 0 END;
    -- 214 (t2): svd = -round(qty x prev_value / prev_qty, 4); the full quantity takes the full value.
    IF v_prev_value < 0 THEN
      RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = format('STOCK_VALUE_NEGATIVE_UNEXPLAINED: value=%s, cost=%s', v_prev_value, round(p_qty * v_prev_value / v_prev_qty, 4));
    END IF;
    v_svd := CASE WHEN v_new_qty = 0 THEN -v_prev_value ELSE -round(p_qty * v_prev_value / v_prev_qty, 4) END;
    v_cogs := -v_svd;
    v_new_value := v_prev_value + v_svd;
    v_new_rate := CASE WHEN v_new_qty > 0 THEN v_new_value / v_new_qty ELSE 0 END;
    v_new_queue := CASE WHEN v_new_qty > 0
      THEN jsonb_build_array(jsonb_build_object('qty', v_new_qty, 'rate', v_new_rate))
      ELSE '[]'::jsonb END;
  END IF;

  INSERT INTO public.stock_ledger_entries (
    voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
    posting_date, actual_qty, qty_after_transaction, outgoing_rate,
    valuation_rate, stock_value, stock_value_difference, stock_queue,
    is_cancelled, docstatus, org_id, created_by
  ) VALUES (
    p_voucher_type, p_voucher_id, p_voucher_number, p_product, p_warehouse,
    wardah_internal.org_posting_date_212(p_org, p_posting_date), -p_qty, v_new_qty,
    CASE WHEN p_qty > 0 THEN v_cogs / p_qty ELSE 0 END,
    v_new_rate, v_new_value, v_svd, v_new_queue,
    false, 1, p_org, auth.uid()
  );

  UPDATE public.bins
  SET actual_qty = v_new_qty,
      valuation_rate = v_new_rate,
      stock_value = v_new_value,
      stock_queue = v_new_queue,
      updated_at = now()
  WHERE org_id = p_org AND product_id = p_product AND warehouse_id = p_warehouse;

  SELECT COALESCE(SUM(actual_qty), 0), COALESCE(SUM(stock_value), 0)
  INTO v_prod_qty, v_prod_value
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product;
  v_prod_rate := CASE WHEN v_prod_qty > 0 THEN v_prod_value / v_prod_qty ELSE 0 END;

  UPDATE public.products
  SET stock_quantity = v_prod_qty,
      stock_value = v_prod_value,
      cost_price = CASE WHEN v_prod_qty > 0 THEN v_prod_rate ELSE cost_price END,
      updated_at = now()
  WHERE id = p_product AND org_id = p_org;

  RETURN jsonb_build_object(
    'applied', true,
    'new_qty', v_new_qty,
    'new_rate', round(v_new_rate, 6),
    'new_value', round(v_new_value, 6),
    'cogs', v_cogs,
    'stock_value_difference', v_svd,
    'method', v_method
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('215', 'public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)', 'd0c222a509009c9b65cffbcb986a22b7', $t216body$CREATE OR REPLACE FUNCTION public.wardah_apply_stock_outgoing(p_org uuid, p_product uuid, p_warehouse uuid, p_qty numeric, p_voucher_type text, p_voucher_id uuid, p_voucher_number text, p_posting_date date, p_source_line_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_method text;
  v_prev_qty numeric;
  v_prev_value numeric;
  v_prev_queue jsonb;
  v_new_qty numeric;
  v_new_value numeric;
  v_new_rate numeric;
  v_new_queue jsonb;
  v_remaining numeric;
  v_take numeric;
  v_batch_qty numeric;
  v_batch_rate numeric;
  v_cogs numeric := 0;
  v_svd numeric;
  v_idx integer;
  v_len integer;
  v_prod_qty numeric;
  v_prod_value numeric;
  v_prod_rate numeric;
  v_total_on_hand numeric;
  v_other_mo_reserved numeric;
BEGIN
  PERFORM public.wardah_assert_org_member(p_org);

  IF p_product IS NULL OR p_warehouse IS NULL OR p_qty IS NULL OR p_qty <= 0 THEN
    RAISE EXCEPTION 'INVALID_STOCK_OUT_PARAMETERS';
  END IF;

  IF lower(btrim(COALESCE(p_voucher_type, ''))) = 'stock adjustment' THEN
    IF p_source_line_id IS NULL THEN
      RAISE EXCEPTION 'STOCK_SOURCE_LINE_REQUIRED';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.stock_adjustment_items sai
      JOIN public.stock_adjustments sa ON sa.id = sai.adjustment_id
      WHERE sai.id = p_source_line_id
        AND sai.adjustment_id = p_voucher_id
        AND sai.organization_id = p_org
        AND sai.product_id = p_product
        AND COALESCE(sai.warehouse_id, sa.warehouse_id) = p_warehouse
        AND COALESCE(sa.org_id, sa.organization_id) = p_org
    ) THEN
      RAISE EXCEPTION 'STOCK_SOURCE_LINE_MISMATCH';
    END IF;
  END IF;

  SELECT COALESCE(valuation_method::text, 'Weighted Average')
  INTO v_method
  FROM public.products
  WHERE id = p_product AND org_id = p_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND_OR_WRONG_ORG';
  END IF;

  PERFORM public.wardah_lock_products_for_stock_write(
    p_org,
    ARRAY[p_product]::uuid[]
  );

  PERFORM 1
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product
  ORDER BY warehouse_id, id
  FOR UPDATE;

  SELECT COALESCE(SUM(actual_qty), 0)
  INTO v_total_on_hand
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product;

  SELECT COALESCE(SUM(GREATEST(
    quantity_reserved
      - COALESCE(quantity_consumed, 0)
      - COALESCE(quantity_released, 0),
    0
  )), 0)
  INTO v_other_mo_reserved
  FROM public.material_reservations
  WHERE org_id = p_org
    AND product_id = p_product
    AND status = 'reserved'
    AND NOT (
      lower(COALESCE(p_voucher_type, '')) = 'material consumption'
      AND p_voucher_id IS NOT NULL
      AND mo_id = p_voucher_id
    );

  IF v_total_on_hand - p_qty < v_other_mo_reserved THEN
    RAISE EXCEPTION
      'INSUFFICIENT_UNRESERVED_STOCK: on_hand=%, protected_mo=%, requested=%',
      v_total_on_hand,
      v_other_mo_reserved,
      p_qty;
  END IF;

  SELECT COALESCE(actual_qty, 0),
         COALESCE(stock_value, 0),
         COALESCE(stock_queue, '[]'::jsonb)
  INTO v_prev_qty, v_prev_value, v_prev_queue
  FROM public.bins
  WHERE org_id = p_org
    AND product_id = p_product
    AND warehouse_id = p_warehouse
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BIN_NOT_FOUND';
  END IF;
  IF v_prev_qty < p_qty THEN
    RAISE EXCEPTION 'INSUFFICIENT_STOCK: available=%, required=%', v_prev_qty, p_qty;
  END IF;

  v_new_qty := v_prev_qty - p_qty;
  v_new_queue := v_prev_queue;

  IF v_method IN ('FIFO', 'LIFO') AND jsonb_array_length(v_new_queue) > 0 THEN
    v_remaining := p_qty;
    WHILE v_remaining > 0 LOOP
      v_len := jsonb_array_length(v_new_queue);
      IF v_len = 0 THEN
        RAISE EXCEPTION 'STOCK_QUEUE_INSUFFICIENT';
      END IF;
      v_idx := CASE WHEN v_method = 'FIFO' THEN 0 ELSE v_len - 1 END;
      v_batch_qty := COALESCE((v_new_queue -> v_idx ->> 'qty')::numeric, 0);
      v_batch_rate := COALESCE((v_new_queue -> v_idx ->> 'rate')::numeric, 0);
      IF v_batch_qty <= 0 THEN
        v_new_queue := v_new_queue - v_idx;
        CONTINUE;
      END IF;
      v_take := LEAST(v_remaining, v_batch_qty);
      v_cogs := v_cogs + (v_take * v_batch_rate);
      v_remaining := v_remaining - v_take;
      IF v_take = v_batch_qty THEN
        v_new_queue := v_new_queue - v_idx;
      ELSE
        v_new_queue := jsonb_set(
          v_new_queue,
          ARRAY[v_idx::text, 'qty'],
          to_jsonb(v_batch_qty - v_take),
          false
        );
      END IF;
    END LOOP;
    -- 214 (t2): FIFO/LIFO keep their queue cost (the batches taken above, oldest or newest first); only the
    -- stored value is rounded once to 4dp, and the full quantity takes the full value; bin = prev + svd.
    -- A value that would go below zero is not capped silently (review 2026-12-06, item 5).
    IF v_prev_value < 0 OR (v_new_qty > 0 AND round(v_cogs, 4) > v_prev_value) THEN
      RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = format('STOCK_VALUE_NEGATIVE_UNEXPLAINED: value=%s, cost=%s', v_prev_value, round(v_cogs, 4));
    END IF;
    v_svd := CASE WHEN v_new_qty = 0 THEN -v_prev_value ELSE -round(v_cogs, 4) END;
    v_cogs := -v_svd;
    v_new_value := v_prev_value + v_svd;
    IF v_new_qty = 0 THEN
      v_new_rate := 0;
      v_new_queue := '[]'::jsonb;
    ELSE
      v_len := jsonb_array_length(v_new_queue);
      v_idx := CASE WHEN v_method = 'FIFO' THEN 0 ELSE v_len - 1 END;
      v_new_rate := COALESCE((v_new_queue -> v_idx ->> 'rate')::numeric, 0);
    END IF;
  ELSE
    v_batch_rate := CASE WHEN v_prev_qty > 0 THEN v_prev_value / v_prev_qty ELSE 0 END;
    -- 214 (t2): svd = -round(qty x prev_value / prev_qty, 4); the full quantity takes the full value.
    IF v_prev_value < 0 THEN
      RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = format('STOCK_VALUE_NEGATIVE_UNEXPLAINED: value=%s, cost=%s', v_prev_value, round(p_qty * v_prev_value / v_prev_qty, 4));
    END IF;
    v_svd := CASE WHEN v_new_qty = 0 THEN -v_prev_value ELSE -round(p_qty * v_prev_value / v_prev_qty, 4) END;
    v_cogs := -v_svd;
    v_new_value := v_prev_value + v_svd;
    v_new_rate := CASE WHEN v_new_qty > 0 THEN v_new_value / v_new_qty ELSE 0 END;
    v_new_queue := CASE
      WHEN v_new_qty > 0
        THEN jsonb_build_array(jsonb_build_object('qty', v_new_qty, 'rate', v_new_rate))
      ELSE '[]'::jsonb
    END;
  END IF;

  INSERT INTO public.stock_ledger_entries (
    voucher_type,
    voucher_id,
    voucher_number,
    product_id,
    warehouse_id,
    posting_date,
    actual_qty,
    qty_after_transaction,
    outgoing_rate,
    valuation_rate,
    stock_value,
    stock_value_difference,
    stock_queue,
    is_cancelled,
    docstatus,
    org_id,
    created_by,
    source_line_id
  ) VALUES (
    p_voucher_type,
    p_voucher_id,
    p_voucher_number,
    p_product,
    p_warehouse,
    wardah_internal.org_posting_date_212(p_org, p_posting_date),
    -p_qty,
    v_new_qty,
    CASE WHEN p_qty > 0 THEN v_cogs / p_qty ELSE 0 END,
    v_new_rate,
    v_new_value,
    v_svd,
    v_new_queue,
    false,
    1,
    p_org,
    auth.uid(),
    p_source_line_id
  );

  UPDATE public.bins
  SET actual_qty = v_new_qty,
      valuation_rate = v_new_rate,
      stock_value = v_new_value,
      stock_queue = v_new_queue,
      updated_at = now()
  WHERE org_id = p_org
    AND product_id = p_product
    AND warehouse_id = p_warehouse;

  SELECT COALESCE(SUM(actual_qty), 0),
         COALESCE(SUM(stock_value), 0)
  INTO v_prod_qty, v_prod_value
  FROM public.bins
  WHERE org_id = p_org AND product_id = p_product;
  v_prod_rate := CASE WHEN v_prod_qty > 0 THEN v_prod_value / v_prod_qty ELSE 0 END;

  UPDATE public.products
  SET stock_quantity = v_prod_qty,
      stock_value = v_prod_value,
      cost_price = CASE WHEN v_prod_qty > 0 THEN v_prod_rate ELSE cost_price END,
      updated_at = now()
  WHERE id = p_product AND org_id = p_org;

  RETURN jsonb_build_object(
    'applied', true,
    'new_qty', v_new_qty,
    'new_rate', round(v_new_rate, 6),
    'new_value', round(v_new_value, 6),
    'cogs', v_cogs,
    'stock_value_difference', v_svd,
    'method', v_method,
    'source_line_id', p_source_line_id
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('writers', 'public.rpc_post_goods_receipt(jsonb)', '12afd017a5f78de371c4396865b3fad6', $t216body$CREATE OR REPLACE FUNCTION public.rpc_post_goods_receipt(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  c_lines_key CONSTANT text := 'lines';
  c_number_attempt_limit CONSTANT integer := 100;
  c_quality_accepted CONSTANT text := 'accepted';
  c_quality_rejected CONSTANT text := 'rejected';
  c_receipt_sequence CONSTANT regclass := 'public.goods_receipt_number_seq'::regclass;
  v_org uuid; v_uid uuid; v_gr_id uuid; v_gr_number text; v_po_id uuid;
  v_po_status text; v_po_vendor uuid; v_vendor_id uuid; v_wh_id uuid;
  v_idem_key text; v_req_hash text; v_existing_id uuid; v_existing_no text; v_existing_hash text;
  v_line jsonb; v_line_no integer:=0; v_product uuid; v_uom uuid; v_base_uom uuid;
  v_payload_uom uuid; v_qty_entered numeric; v_qty_base numeric;
  v_ordered_entered numeric; v_ordered_base numeric; v_factor numeric;
  v_cost_entered numeric; v_cost_base numeric; v_payload_cost numeric;
  v_payload_cost_base numeric; v_quality text;
  v_total numeric:=0; v_pol record; v_pol_id uuid; v_recv_date date; v_stock jsonb;
  v_pending numeric; v_committed numeric; v_consumes boolean;
  v_number_attempt integer:=0;
  v_receipt_sequence bigint;
  v_products uuid[];
  v_locked_products uuid[];
BEGIN
  IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'GR_PAYLOAD_OBJECT_REQUIRED';
  END IF;

  v_org:=public.wardah_org_id(NULLIF(p_payload->>'tenant_id','')::uuid);
  IF v_org IS NULL THEN RAISE EXCEPTION 'ORG_NOT_RESOLVED'; END IF;
  v_uid:=auth.uid(); PERFORM public.wardah_assert_org_member(v_org);

  -- Idempotent replay is resolved before every business gate below.
  -- A retry of the receipt that closed a purchase order must return the original
  -- document, not PO_NOT_RECEIVABLE: by then the order is legitimately
  -- 'fully_received', and the same is true once a period closes or a line is
  -- exhausted. Gating a replay on state that the original call itself produced
  -- makes the final receipt of every order unconfirmable after a timeout.
  -- The lock is taken first so a concurrent duplicate serializes here and finds
  -- the committed row instead of racing past this check into a second insert.
  PERFORM pg_advisory_xact_lock(hashtext('goods_receipts:'||v_org::text));
  v_req_hash:=md5((p_payload-'idempotency_key')::text);
  v_idem_key:=NULLIF(p_payload->>'idempotency_key','');
  IF v_idem_key IS NOT NULL THEN
    SELECT id,receipt_number,request_hash INTO v_existing_id,v_existing_no,v_existing_hash
    FROM public.goods_receipts
    WHERE org_id=v_org AND idempotency_key=v_idem_key;
    IF FOUND THEN
      IF v_existing_hash IS NULL OR v_existing_hash<>v_req_hash THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
      END IF;
      RETURN jsonb_build_object(
        'success',true,
        'goods_receipt_id',v_existing_id,
        'receipt_number',v_existing_no,
        'idempotent_replay',true,
        'inventory_atomic',true,
        'uom_atomic',true,
        'po_snapshot_atomic',true,
        'quality_aware_contract',true
      );
    END IF;
  END IF;

  v_vendor_id:=NULLIF(p_payload->>'vendor_id','')::uuid;
  IF v_vendor_id IS NULL THEN RAISE EXCEPTION 'INVALID_PAYLOAD: vendor_id required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.vendors WHERE id=v_vendor_id AND org_id=v_org) THEN
    RAISE EXCEPTION 'VENDOR_NOT_FOUND';
  END IF;
  IF jsonb_typeof(COALESCE(p_payload->c_lines_key,'[]'::jsonb))<>'array'
     OR jsonb_array_length(COALESCE(p_payload->c_lines_key,'[]'::jsonb))=0 THEN
    RAISE EXCEPTION 'INVALID_PAYLOAD: receipt lines required';
  END IF;
  v_wh_id:=NULLIF(p_payload->>'warehouse_id','')::uuid;
  IF v_wh_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.warehouses WHERE id=v_wh_id AND org_id=v_org
  ) THEN
    RAISE EXCEPTION 'WAREHOUSE_REQUIRED_OR_WRONG_ORG';
  END IF;

  v_po_id:=NULLIF(p_payload->>'purchase_order_id','')::uuid;
  IF v_po_id IS NOT NULL THEN
    SELECT status,vendor_id INTO v_po_status,v_po_vendor
    FROM public.purchase_orders
    WHERE id=v_po_id AND org_id=v_org
    FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'PO_NOT_FOUND'; END IF;
    -- 'submitted' is not receivable: receiving an unapproved order would bypass
    -- the approval gate that governs inventory and GL impact.
    IF v_po_status NOT IN ('approved','partially_received') THEN
      RAISE EXCEPTION 'PO_NOT_RECEIVABLE: %',v_po_status;
    END IF;
    IF v_po_vendor IS NOT NULL AND v_po_vendor<>v_vendor_id THEN
      RAISE EXCEPTION 'VENDOR_MISMATCH';
    END IF;
  END IF;

  v_recv_date:=wardah_internal.org_posting_date_212(v_org,NULLIF(p_payload->>'receipt_date','')::date);
  PERFORM public.assert_period_open(v_org,v_recv_date);

  -- M191 Fix E: candidate extraction must not decide line validity or reorder
  -- Migration 177's sequential line errors. PostgreSQL's own UUID validator
  -- gates the cast; malformed/non-object/nonexistent candidates simply do not
  -- enter the prelock set and are left for the unchanged loop to reject.
  v_products := ARRAY(
    SELECT DISTINCT p.id
    FROM jsonb_array_elements(p_payload->c_lines_key) AS line(value)
    JOIN public.products p
      ON p.org_id = v_org
     AND p.id = CASE
                  WHEN pg_input_is_valid(line.value->>'product_id', 'uuid')
                  THEN (line.value->>'product_id')::uuid
                  ELSE NULL
                END
  );
  v_locked_products :=
    public.wardah_lock_products_for_stock_write(v_org, v_products);

  -- Migration 177: a database sequence is global (matching the global UNIQUE
  -- constraint), concurrency-safe, and never truncates legacy timestamp-shaped
  -- receipt numbers through lpad(..., 6). The retry closes the narrow upgrade
  -- race where an invocation of the old allocator commits after sequence seed.
  LOOP
    v_number_attempt:=v_number_attempt+1;
    SELECT nextval(c_receipt_sequence) INTO v_receipt_sequence;
    v_gr_number := 'GR-' || CASE
      WHEN v_receipt_sequence < 1000000
        THEN lpad(v_receipt_sequence::text, 6, '0')
      ELSE v_receipt_sequence::text
    END;

    BEGIN
      INSERT INTO public.goods_receipts(
        org_id,receipt_number,purchase_order_id,vendor_id,receipt_date,warehouse_id,
        warehouse_location,receiver_name,status,notes,idempotency_key,request_hash,created_by
      ) VALUES(
        v_org,v_gr_number,v_po_id,v_vendor_id,v_recv_date,v_wh_id,
        NULLIF(p_payload->>'warehouse_location',''),NULLIF(p_payload->>'receiver_name',''),
        'confirmed',NULLIF(p_payload->>'notes',''),v_idem_key,v_req_hash,v_uid
      ) RETURNING id INTO v_gr_id;
      EXIT;
    EXCEPTION
      WHEN unique_violation THEN
        IF v_number_attempt<c_number_attempt_limit AND EXISTS (
          SELECT 1
          FROM public.goods_receipts
          WHERE receipt_number=v_gr_number
        ) THEN
          CONTINUE;
        END IF;
        RAISE;
    END;
  END LOOP;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_payload->c_lines_key) LOOP
    v_line_no:=v_line_no+1;
    IF jsonb_typeof(v_line) <> 'object' THEN
      RAISE EXCEPTION 'GR_LINE_OBJECT_REQUIRED: line=%',v_line_no;
    END IF;

    v_product:=NULLIF(v_line->>'product_id','')::uuid;
    SELECT p.base_uom_id INTO v_base_uom
    FROM public.products p
    WHERE p.id=v_product AND p.org_id=v_org;
    IF v_product IS NULL OR NOT FOUND THEN
      RAISE EXCEPTION 'ITEM_NOT_FOUND: line=%',v_line_no;
    END IF;
    IF v_product IS NULL
       OR NOT COALESCE(v_product = ANY(v_locked_products), false) THEN
      RAISE EXCEPTION 'PRODUCT_NOT_PRELOCKED: %', v_product;
    END IF;

    v_quality:=COALESCE(NULLIF(v_line->>'quality_status',''),c_quality_accepted);
    IF v_quality NOT IN (c_quality_accepted,c_quality_rejected,'pending_inspection') THEN
      RAISE EXCEPTION 'INVALID_QUALITY_STATUS: line=%',v_line_no;
    END IF;

    v_pol_id:=NULLIF(v_line->>'purchase_order_line_id','')::uuid;
    v_payload_uom:=NULLIF(v_line->>'uom_id','')::uuid;
    v_payload_cost:=NULLIF(v_line->>'unit_cost_entered','')::numeric;
    v_payload_cost_base:=NULLIF(v_line->>'unit_cost','')::numeric;

    IF v_pol_id IS NOT NULL THEN
      IF v_po_id IS NULL THEN RAISE EXCEPTION 'PO_REQUIRED: line=%',v_line_no; END IF;

      -- No resolution flow exists to move a pending quantity to accepted or
      -- rejected, so accepting one here would strand the contract balance
      -- permanently: no inventory, no GRNI, and no way to close or reopen the
      -- order. Refuse at the entry point instead of creating unresolvable state.
      IF v_quality='pending_inspection' THEN
        RAISE EXCEPTION 'PENDING_INSPECTION_REQUIRES_RESOLUTION_FLOW: line=%',v_line_no;
      END IF;

      SELECT
        purchase_order_id,
        product_id,
        quantity,
        COALESCE(received_quantity,0) AS received,
        COALESCE(accepted_quantity,0) AS accepted,
        COALESCE(rejected_quantity,0) AS rejected,
        uom_id,
        qty_entered,
        conversion_factor_snapshot,
        unit_price,
        unit_price_entered
      INTO v_pol
      FROM public.purchase_order_lines
      WHERE id=v_pol_id AND org_id=v_org
      FOR UPDATE;

      IF NOT FOUND OR v_pol.purchase_order_id<>v_po_id THEN
        RAISE EXCEPTION 'INVALID_PO_LINE: line=%',v_line_no;
      END IF;
      IF v_pol.product_id<>v_product THEN RAISE EXCEPTION 'PRODUCT_MISMATCH'; END IF;

      v_uom:=COALESCE(v_pol.uom_id,v_base_uom);

      -- Fail closed instead of silently assuming factor 1. A line denominated in a
      -- non-base unit with no legal snapshot cannot be converted without guessing,
      -- and guessing writes a wrong base quantity and cost with no error at all.
      IF v_pol.conversion_factor_snapshot IS NULL OR v_pol.conversion_factor_snapshot<=0 THEN
        IF v_uom IS DISTINCT FROM v_base_uom THEN
          RAISE EXCEPTION 'PO_LINE_SNAPSHOT_MISSING: line=%',v_line_no;
        END IF;
        -- Base unit and no snapshot: entered and base are the same quantity by
        -- definition, so factor 1 is a fact here rather than an assumption.
        v_factor:=1;
      ELSE
        v_factor:=v_pol.conversion_factor_snapshot;
      END IF;

      v_ordered_base:=v_pol.quantity;
      v_ordered_entered:=COALESCE(v_pol.qty_entered,round(v_pol.quantity/v_factor,6));
      v_cost_base:=v_pol.unit_price;
      v_cost_entered:=COALESCE(v_pol.unit_price_entered,round(v_pol.unit_price*v_factor,6));

      v_qty_entered:=NULLIF(v_line->>'qty_entered','')::numeric;
      IF v_qty_entered IS NULL THEN
        -- Legacy callers send received_quantity/unit_cost in base units while the
        -- snapshot contract is expressed in entered units. The two are provably
        -- identical only at factor 1; anywhere else the payload is ambiguous and
        -- must be refused rather than silently inflated by the factor.
        IF v_factor<>1 THEN
          RAISE EXCEPTION 'RECEIPT_SNAPSHOT_CONTRACT_REQUIRED: line=%',v_line_no;
        END IF;
        v_qty_entered:=NULLIF(v_line->>'received_quantity','')::numeric;
      END IF;
      IF v_qty_entered IS NULL OR v_qty_entered<=0 THEN
        RAISE EXCEPTION 'RECEIPT_QUANTITY_MUST_BE_POSITIVE: line=%',v_line_no;
      END IF;

      IF v_payload_uom IS NOT NULL AND v_payload_uom<>v_uom THEN
        RAISE EXCEPTION 'RECEIPT_UOM_MISMATCH: line=%',v_line_no;
      END IF;
      IF v_payload_cost IS NOT NULL AND abs(v_payload_cost-v_cost_entered)>0.000001 THEN
        RAISE EXCEPTION 'RECEIPT_COST_MISMATCH: line=%',v_line_no;
      END IF;
      -- Legacy base-unit cost is only unambiguous at factor 1, where entered and
      -- base rates coincide. Beyond that the explicit field is mandatory above.
      IF v_payload_cost IS NULL AND v_payload_cost_base IS NOT NULL
         AND abs(v_payload_cost_base-v_cost_base)>0.000001 THEN
        RAISE EXCEPTION 'RECEIPT_COST_MISMATCH: line=%',v_line_no;
      END IF;

      v_qty_base:=round(v_qty_entered*v_factor,6);
      IF v_qty_base<=0 THEN
        RAISE EXCEPTION 'RECEIPT_BASE_QUANTITY_MUST_BE_POSITIVE: line=%',v_line_no;
      END IF;

      -- Contract balance, not physical balance. Accepted units are final and any
      -- pending units are still claimable, so both hold the balance; rejected
      -- units release it so a replacement delivery does not trip OVER_RECEIPT.
      v_pending:=GREATEST(v_pol.received-v_pol.accepted-v_pol.rejected,0);
      v_committed:=v_pol.accepted+v_pending;
      v_consumes:=(v_quality=c_quality_accepted);

      IF v_consumes AND v_committed+v_qty_base>v_pol.quantity THEN
        RAISE EXCEPTION 'OVER_RECEIPT: remaining=%, requested_base=%',
          v_pol.quantity-v_committed,v_qty_base;
      END IF;

      -- A rejected quantity releases balance rather than consuming it, so it is
      -- not covered by OVER_RECEIPT above. Without its own ceiling a vendor could
      -- be recorded as delivering — and the buyer as rejecting — an unbounded
      -- quantity against a finite order. A single shipment may not exceed the
      -- balance that was open when it arrived.
      IF v_quality=c_quality_rejected THEN
        IF v_qty_base>v_pol.quantity-v_committed THEN
          RAISE EXCEPTION 'REJECTED_QUANTITY_EXCEEDS_OPEN_BALANCE: remaining=%, requested_base=%',
            v_pol.quantity-v_committed,v_qty_base;
        END IF;
      END IF;

      -- received_quantity keeps its physical meaning for every quality status.
      -- Only the accepted/rejected split is quality driven.
      UPDATE public.purchase_order_lines
      SET received_quantity=v_pol.received+v_qty_base,
          accepted_quantity=v_pol.accepted+CASE WHEN v_quality=c_quality_accepted THEN v_qty_base ELSE 0 END,
          rejected_quantity=v_pol.rejected+CASE WHEN v_quality=c_quality_rejected THEN v_qty_base ELSE 0 END
      WHERE id=v_pol_id;
    ELSE
      v_qty_entered:=COALESCE(
        NULLIF(v_line->>'qty_entered','')::numeric,
        NULLIF(v_line->>'received_quantity','')::numeric
      );
      IF v_qty_entered IS NULL OR v_qty_entered<=0 THEN
        RAISE EXCEPTION 'RECEIPT_QUANTITY_MUST_BE_POSITIVE: line=%',v_line_no;
      END IF;
      v_uom:=COALESCE(v_payload_uom,v_base_uom);
      v_ordered_entered:=COALESCE(
        NULLIF(v_line->>'ordered_qty_entered','')::numeric,
        NULLIF(v_line->>'ordered_quantity','')::numeric,
        v_qty_entered
      );
      v_cost_entered:=COALESCE(v_payload_cost,v_payload_cost_base);
      IF v_ordered_entered IS NULL OR v_ordered_entered<0
         OR v_cost_entered IS NULL OR v_cost_entered<0 THEN
        RAISE EXCEPTION 'INVALID_LINE: line=%',v_line_no;
      END IF;
      v_factor:=public.wardah_uom_factor(v_org,v_product,v_uom,v_recv_date::timestamptz);
      v_qty_base:=round(v_qty_entered*v_factor,6);
      v_ordered_base:=round(v_ordered_entered*v_factor,6);
      v_cost_base:=round(v_cost_entered/v_factor,6);
    END IF;

    INSERT INTO public.goods_receipt_lines(
      org_id,goods_receipt_id,purchase_order_line_id,product_id,
      ordered_quantity,received_quantity,unit_cost,quality_status,notes,
      uom_id,qty_entered,conversion_factor_snapshot,unit_cost_entered
    ) VALUES(
      v_org,v_gr_id,v_pol_id,v_product,
      v_ordered_base,v_qty_base,v_cost_base,v_quality,NULLIF(v_line->>'notes',''),
      v_uom,v_qty_entered,v_factor,v_cost_entered
    );

    IF v_quality=c_quality_accepted AND v_qty_base>0 THEN
      v_stock:=public.wardah_apply_stock_incoming(
        v_org,v_product,v_wh_id,v_qty_base,v_cost_base,
        'Goods Receipt',v_gr_id,v_gr_number,v_recv_date
      );
      IF NOT COALESCE((v_stock->>'applied')::boolean,false) THEN
        RAISE EXCEPTION 'STOCK_IN_NOT_APPLIED: %',v_stock;
      END IF;
      v_total:=v_total+(v_qty_base*v_cost_base);
    END IF;
  END LOOP;

  -- Receipt status follows the accepted quantity: a rejected delivery must never
  -- close a purchase order that produced no inventory and no GRNI value.
  IF v_po_id IS NOT NULL THEN
    UPDATE public.purchase_orders po
    SET status=CASE WHEN NOT EXISTS(
      SELECT 1
      FROM public.purchase_order_lines l
      WHERE l.purchase_order_id=po.id
        AND COALESCE(l.accepted_quantity,0)<l.quantity
    ) THEN 'fully_received' ELSE 'partially_received' END
    WHERE po.id=v_po_id;
  END IF;

  IF v_total>0 THEN
    PERFORM public.rpc_post_event_journal(
      'GR_RECEIPT',v_total,'استلام بضاعة '||v_gr_number,
      'GOODS_RECEIPT',v_gr_id,v_org,'GR_RECEIPT:'||v_gr_id::text,NULL
    );
  END IF;

  RETURN jsonb_build_object(
    'success',true,
    'goods_receipt_id',v_gr_id,
    'receipt_number',v_gr_number,
    'total_value',round(v_total,6),
    'lines_processed',v_line_no,
    'inventory_atomic',true,
    'uom_atomic',true,
    'po_snapshot_atomic',true,
    'quality_aware_contract',true
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('writers', 'public.rpc_post_delivery_note(jsonb)', '99b40348f1a8d2997a28b9890a65402f', $t216body$CREATE OR REPLACE FUNCTION public.rpc_post_delivery_note(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_org uuid; v_uid uuid; v_dn_id uuid; v_dn_number text; v_invoice_id uuid;
  v_inv_customer uuid; v_payload_customer uuid; v_idem_key text; v_req_hash text;
  v_existing_id uuid; v_existing_no text; v_existing_hash text; v_allow_over boolean;
  v_line jsonb; v_inv_line record; v_product uuid; v_uom uuid; v_qty_entered numeric;
  v_qty_base numeric; v_factor numeric; v_root_warehouse uuid; v_warehouse uuid; v_bin_count integer;
  v_stock jsonb; v_line_cogs numeric; v_unit_cost numeric; v_total_cogs numeric:=0; v_line_no integer:=0; v_date date;
  v_products uuid[];
  v_locked_products uuid[];
BEGIN
  v_org:=public.wardah_org_id(NULLIF(p_payload->>'tenant_id','')::uuid);
  IF v_org IS NULL THEN RAISE EXCEPTION 'ORG_NOT_RESOLVED'; END IF;
  v_uid:=auth.uid(); PERFORM public.wardah_assert_org_member(v_org);
  v_invoice_id:=NULLIF(p_payload->>'sales_invoice_id','')::uuid;
  IF v_invoice_id IS NULL THEN RAISE EXCEPTION 'INVALID_PAYLOAD: sales_invoice_id required'; END IF;
  IF jsonb_typeof(COALESCE(p_payload->'lines','[]'::jsonb))<>'array' OR jsonb_array_length(COALESCE(p_payload->'lines','[]'::jsonb))=0 THEN
    RAISE EXCEPTION 'INVALID_PAYLOAD: delivery lines required'; END IF;
  v_allow_over:=COALESCE(NULLIF(p_payload->>'allow_over_delivery','')::boolean,false);
  IF v_allow_over AND NOT public.wardah_is_org_admin(v_org) THEN v_allow_over:=false; END IF;
  v_date:=wardah_internal.org_posting_date_212(v_org,NULLIF(p_payload->>'delivery_date','')::date); PERFORM public.assert_period_open(v_org,v_date);
  v_root_warehouse:=NULLIF(p_payload->>'warehouse_id','')::uuid;
  IF v_root_warehouse IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.warehouses WHERE id=v_root_warehouse AND org_id=v_org) THEN
    RAISE EXCEPTION 'WAREHOUSE_NOT_FOUND_OR_WRONG_ORG'; END IF;

  PERFORM pg_advisory_xact_lock(hashtext('delivery_notes:'||v_org::text));
  v_req_hash:=md5((p_payload-'idempotency_key')::text); v_idem_key:=NULLIF(p_payload->>'idempotency_key','');
  IF v_idem_key IS NOT NULL THEN
    SELECT id,delivery_number,request_hash INTO v_existing_id,v_existing_no,v_existing_hash
    FROM public.delivery_notes WHERE org_id=v_org AND idempotency_key=v_idem_key;
    IF FOUND THEN
      IF v_existing_hash IS NULL OR v_existing_hash<>v_req_hash THEN RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED'; END IF;
      SELECT COALESCE(sum(quantity_delivered*unit_cost_at_delivery),0) INTO v_total_cogs
      FROM public.delivery_note_lines WHERE delivery_note_id=v_existing_id;
      RETURN jsonb_build_object('success',true,'delivery_id',v_existing_id,'delivery_number',v_existing_no,
        'total_cogs',round(v_total_cogs,6),'idempotent_replay',true,'inventory_atomic',true,'uom_atomic',true);
    END IF;
  END IF;

  SELECT customer_id INTO v_inv_customer FROM public.sales_invoices WHERE id=v_invoice_id AND org_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'INVOICE_NOT_FOUND'; END IF;
  v_payload_customer:=NULLIF(p_payload->>'customer_id','')::uuid;
  IF v_payload_customer IS NOT NULL AND v_payload_customer<>v_inv_customer THEN RAISE EXCEPTION 'CUSTOMER_MISMATCH'; END IF;

  -- M191 Fix E: freeze the payload-referenced invoice-line identity rows before
  -- acquiring products. Invalid/missing ids are excluded without raising so the
  -- unchanged loop remains authoritative for LINE_REQUIRED/INVALID_INVOICE_LINE
  -- and raw-cast ordering. The inner query locks rows deterministically; DISTINCT
  -- is deliberately applied only after those rows have been locked.
  v_products := ARRAY(
    SELECT DISTINCT product_id
    FROM (
      SELECT sil.product_id
      FROM jsonb_array_elements(p_payload->'lines') AS line(value)
      JOIN public.sales_invoice_lines sil
        ON sil.invoice_id = v_invoice_id
       AND sil.org_id = v_org
       AND sil.id = CASE
                      WHEN pg_input_is_valid(
                        line.value->>'sales_invoice_line_id', 'uuid')
                      THEN (line.value->>'sales_invoice_line_id')::uuid
                      ELSE NULL
                    END
      ORDER BY sil.id
      FOR UPDATE OF sil
    ) locked
  );
  v_locked_products :=
    public.wardah_lock_products_for_stock_write(v_org, v_products);

  SELECT 'DN-'||lpad((COALESCE(max(NULLIF(regexp_replace(delivery_number,'\D','','g'),''))::bigint,0)+1)::text,6,'0')
    INTO v_dn_number FROM public.delivery_notes WHERE org_id=v_org AND delivery_number~'^DN-\d+$';
  v_dn_number:=COALESCE(v_dn_number,'DN-000001');
  INSERT INTO public.delivery_notes(org_id,delivery_number,sales_invoice_id,customer_id,delivery_date,warehouse_id,
    vehicle_number,driver_name,status,notes,idempotency_key,request_hash,created_by)
  VALUES(v_org,v_dn_number,v_invoice_id,v_inv_customer,v_date,v_root_warehouse,NULLIF(p_payload->>'vehicle_number',''),
    NULLIF(p_payload->>'driver_name',''),'delivered',NULLIF(p_payload->>'notes',''),v_idem_key,v_req_hash,v_uid)
  RETURNING id INTO v_dn_id;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_payload->'lines') LOOP
    v_line_no:=v_line_no+1;
    IF NULLIF(v_line->>'sales_invoice_line_id','') IS NULL THEN RAISE EXCEPTION 'LINE_REQUIRED: sales_invoice_line_id line=%',v_line_no; END IF;
    SELECT id,product_id,quantity,unit_price,COALESCE(delivered_quantity,0) AS delivered INTO v_inv_line
    FROM public.sales_invoice_lines WHERE id=(v_line->>'sales_invoice_line_id')::uuid AND invoice_id=v_invoice_id AND org_id=v_org FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'INVALID_INVOICE_LINE: line=%',v_line_no; END IF;
    v_product:=v_inv_line.product_id;
    IF v_product IS NULL
       OR NOT COALESCE(v_product = ANY(v_locked_products), false) THEN
      RAISE EXCEPTION 'PRODUCT_NOT_PRELOCKED: %', v_product;
    END IF;
    IF NULLIF(v_line->>'item_id','') IS NOT NULL AND (v_line->>'item_id')::uuid<>v_product THEN RAISE EXCEPTION 'PRODUCT_MISMATCH: line=%',v_line_no; END IF;
    SELECT COALESCE(NULLIF(v_line->>'uom_id','')::uuid,p.base_uom_id) INTO v_uom FROM public.products p WHERE p.id=v_product AND p.org_id=v_org;
    v_qty_entered:=COALESCE(NULLIF(v_line->>'qty_entered','')::numeric,NULLIF(v_line->>'delivered_quantity','')::numeric);
    IF v_qty_entered IS NULL OR v_qty_entered<=0 THEN RAISE EXCEPTION 'INVALID_DELIVERY_QUANTITY: line=%',v_line_no; END IF;
    v_factor:=public.wardah_uom_factor(v_org,v_product,v_uom,v_date::timestamptz); v_qty_base:=round(v_qty_entered*v_factor,6);
    IF NOT v_allow_over AND v_inv_line.delivered+v_qty_base>v_inv_line.quantity THEN
      RAISE EXCEPTION 'OVER_DELIVERY: remaining=%, requested_base=%',v_inv_line.quantity-v_inv_line.delivered,v_qty_base; END IF;
    v_warehouse:=COALESCE(NULLIF(v_line->>'warehouse_id','')::uuid,v_root_warehouse);
    IF v_warehouse IS NULL THEN
      SELECT count(*),min(warehouse_id) INTO v_bin_count,v_warehouse FROM public.bins
      WHERE org_id=v_org AND product_id=v_product AND actual_qty>=v_qty_base;
      IF v_bin_count<>1 THEN RAISE EXCEPTION 'WAREHOUSE_REQUIRED_FOR_DELIVERY'; END IF;
    END IF;
    v_stock:=public.wardah_apply_stock_outgoing(v_org,v_product,v_warehouse,v_qty_base,
      'Delivery Note',v_dn_id,v_dn_number,v_date);
    IF NOT COALESCE((v_stock->>'applied')::boolean,false) THEN RAISE EXCEPTION 'STOCK_OUT_NOT_APPLIED: %',v_stock; END IF;
    v_line_cogs:=COALESCE((v_stock->>'cogs')::numeric,0); v_unit_cost:=CASE WHEN v_qty_base>0 THEN v_line_cogs/v_qty_base ELSE 0 END;
    v_total_cogs:=v_total_cogs+v_line_cogs;
    INSERT INTO public.delivery_note_lines(org_id,delivery_note_id,sales_invoice_line_id,product_id,invoiced_quantity,
      delivered_quantity,quantity_delivered,unit_price,unit_cost_at_delivery,notes,uom_id,qty_entered,
      conversion_factor_snapshot,unit_price_entered,warehouse_id)
    VALUES(v_org,v_dn_id,v_inv_line.id,v_product,v_inv_line.quantity,v_qty_base,v_qty_base,v_inv_line.unit_price,
      v_unit_cost,NULLIF(v_line->>'notes',''),v_uom,v_qty_entered,v_factor,
      COALESCE(NULLIF(v_line->>'unit_price_entered','')::numeric,v_inv_line.unit_price*v_factor),v_warehouse);
    -- Cumulative weighted average across partial deliveries, so the generated
    -- invoice-line cogs equals the exact summed delivery COGS once fully delivered.
    UPDATE public.sales_invoice_lines
    SET delivered_quantity=v_inv_line.delivered+v_qty_base,
        unit_cost_at_sale=round(
          (v_inv_line.delivered*COALESCE(unit_cost_at_sale,0)+v_line_cogs)
          /(v_inv_line.delivered+v_qty_base),6)
    WHERE id=v_inv_line.id;
  END LOOP;

  IF v_total_cogs>0 THEN PERFORM public.rpc_post_event_journal('COGS_DELIVERY',v_total_cogs,
    'تكلفة بضاعة مباعة - '||v_dn_number,'DELIVERY_NOTE',v_dn_id,v_org,'COGS_DELIVERY:'||v_dn_id::text,NULL); END IF;
  UPDATE public.sales_invoices si SET delivery_status=CASE WHEN NOT EXISTS(
    SELECT 1 FROM public.sales_invoice_lines l WHERE l.invoice_id=si.id AND COALESCE(l.delivered_quantity,0)<l.quantity
  ) THEN 'fully_delivered' ELSE 'partially_delivered' END WHERE si.id=v_invoice_id;
  RETURN jsonb_build_object('success',true,'delivery_id',v_dn_id,'delivery_number',v_dn_number,
    'total_cogs',round(v_total_cogs,6),'lines_processed',v_line_no,'inventory_atomic',true,'uom_atomic',true,'warnings','[]'::jsonb);
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('writers', 'public.rpc_submit_stock_adjustment(uuid)', 'cebca460fcc145093f612b00b9b8a108', $t216body$CREATE OR REPLACE FUNCTION public.rpc_submit_stock_adjustment(p_adjustment_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_adj public.stock_adjustments%rowtype;
  v_item record;
  v_warehouse uuid;
  v_result jsonb;
  v_gl jsonb;
  v_debit uuid;
  v_credit uuid;
  v_amount numeric;
  v_signed_value numeric;
  v_actual_qty numeric;
  v_item_count integer;
  v_distinct_count integer;
  v_products uuid[];
  v_locked_products uuid[];
BEGIN
  SELECT * INTO v_adj
  FROM public.stock_adjustments
  WHERE id = p_adjustment_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ADJUSTMENT_NOT_FOUND'; END IF;

  v_adj.org_id := COALESCE(v_adj.org_id, v_adj.organization_id);
  PERFORM public.wardah_assert_org_admin(v_adj.org_id);

  IF v_adj.status = 'SUBMITTED' THEN
    RETURN jsonb_build_object(
      'success', true,
      'duplicate', true,
      'adjustment_id', v_adj.id,
      'gl_entry_id', v_adj.canonical_gl_entry_id
    );
  END IF;
  IF v_adj.status <> 'DRAFT' THEN RAISE EXCEPTION 'ADJUSTMENT_NOT_DRAFT'; END IF;
  IF COALESCE(v_adj.requires_approval, false) AND v_adj.approved_by IS NULL THEN
    RAISE EXCEPTION 'ADJUSTMENT_APPROVAL_REQUIRED';
  END IF;

  -- M191 Fix E: freeze the complete adjustment-item row set before any later
  -- product-sensitive work. DISTINCT is applied only after individual rows have
  -- been locked in deterministic id order.
  v_products := ARRAY(
    SELECT DISTINCT product_id
    FROM (
      SELECT sai.id, sai.product_id
      FROM public.stock_adjustment_items sai
      WHERE sai.adjustment_id = v_adj.id
      ORDER BY sai.id
      FOR UPDATE
    ) locked
  );

  SELECT count(*),
         count(DISTINCT ROW(product_id, COALESCE(warehouse_id, v_adj.warehouse_id)))
  INTO v_item_count, v_distinct_count
  FROM public.stock_adjustment_items
  WHERE adjustment_id = v_adj.id;

  IF v_item_count = 0 THEN RAISE EXCEPTION 'ADJUSTMENT_REQUIRES_ITEMS'; END IF;
  IF v_item_count <> v_distinct_count THEN
    RAISE EXCEPTION 'DUPLICATE_PRODUCT_WAREHOUSE_LINES';
  END IF;

  v_locked_products :=
    public.wardah_lock_products_for_stock_write(v_adj.org_id, v_products);

  FOR v_item IN
    SELECT *
    FROM public.stock_adjustment_items
    WHERE adjustment_id = v_adj.id
    ORDER BY id
  LOOP
    IF v_item.product_id IS NULL
       OR NOT COALESCE(v_item.product_id = ANY(v_locked_products), false) THEN
      RAISE EXCEPTION 'PRODUCT_NOT_PRELOCKED: %', v_item.product_id;
    END IF;

    v_warehouse := COALESCE(v_item.warehouse_id, v_adj.warehouse_id);
    IF v_warehouse IS NULL THEN RAISE EXCEPTION 'WAREHOUSE_REQUIRED'; END IF;

    IF v_item.difference_qty > 0 THEN
      v_result := public.wardah_apply_stock_incoming(
        v_adj.org_id,
        v_item.product_id,
        v_warehouse,
        v_item.difference_qty,
        COALESCE(v_item.new_rate, v_item.current_rate, 0),
        'Stock Adjustment',
        v_adj.id,
        v_adj.adjustment_number,
        v_adj.posting_date,
        v_item.id
      );
      IF NOT COALESCE((v_result ->> 'applied')::boolean, false) THEN
        RAISE EXCEPTION 'STOCK_IN_NOT_APPLIED: %', v_result;
      END IF;
    ELSIF v_item.difference_qty < 0 THEN
      PERFORM public.wardah_apply_stock_outgoing(
        v_adj.org_id,
        v_item.product_id,
        v_warehouse,
        abs(v_item.difference_qty),
        'Stock Adjustment',
        v_adj.id,
        v_adj.adjustment_number,
        v_adj.posting_date,
        v_item.id
      );
    END IF;
  END LOOP;

  SELECT COALESCE(SUM(actual_qty), 0),
         COALESCE(SUM(stock_value_difference), 0)
  INTO v_actual_qty, v_signed_value
  FROM public.stock_ledger_entries
  WHERE org_id = v_adj.org_id
    AND voucher_type = 'Stock Adjustment'
    AND voucher_id = v_adj.id
    AND COALESCE(is_cancelled, false) = false;

  v_amount := abs(v_signed_value);
  IF v_amount > 0 THEN
    IF v_adj.inventory_account_id IS NULL THEN
      RAISE EXCEPTION 'INVENTORY_ACCOUNT_REQUIRED';
    END IF;
    IF v_signed_value > 0 THEN
      IF v_adj.increase_account_id IS NULL THEN
        RAISE EXCEPTION 'INCREASE_ACCOUNT_REQUIRED';
      END IF;
      v_debit := v_adj.inventory_account_id;
      v_credit := v_adj.increase_account_id;
    ELSE
      IF v_adj.decrease_account_id IS NULL THEN
        RAISE EXCEPTION 'DECREASE_ACCOUNT_REQUIRED';
      END IF;
      v_debit := v_adj.decrease_account_id;
      v_credit := v_adj.inventory_account_id;
    END IF;

    v_gl := public.rpc_create_journal_entry(jsonb_build_object(
      'org_id', v_adj.org_id,
      'entry_date', v_adj.posting_date,
      'reference_type', 'Stock Adjustment',
      'reference_number', v_adj.adjustment_number,
      'description', v_adj.reason,
      'idempotency_key', 'stock-adjustment:' || v_adj.id::text,
      'auto_post', true,
      'lines', jsonb_build_array(
        jsonb_build_object(
          'line_number', 1,
          'account_id', v_debit,
          'debit', v_amount,
          'credit', 0,
          'description', v_adj.reason
        ),
        jsonb_build_object(
          'line_number', 2,
          'account_id', v_credit,
          'debit', 0,
          'credit', v_amount,
          'description', v_adj.reason
        )
      )
    ));
  END IF;

  UPDATE public.stock_adjustments
  SET status = 'SUBMITTED',
      total_qty_difference = v_actual_qty,
      total_value_difference = v_signed_value,
      submitted_by = auth.uid(),
      submitted_at = now(),
      canonical_gl_entry_id = NULLIF(v_gl ->> 'entry_id', '')::uuid,
      updated_by = auth.uid(),
      updated_at = now()
  WHERE id = v_adj.id;

  RETURN jsonb_build_object(
    'success', true,
    'adjustment_id', v_adj.id,
    'actual_qty_difference', v_actual_qty,
    'actual_value_difference', v_signed_value,
    'gl_entry_id', NULLIF(v_gl ->> 'entry_id', '')::uuid
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('writers', 'public.rpc_cancel_stock_adjustment(uuid,text)', '91159ad4275c7bd66652ad4f7b3f553e', $t216body$CREATE OR REPLACE FUNCTION public.rpc_cancel_stock_adjustment(p_adjustment_id uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_adj public.stock_adjustments%rowtype;
  v_sle record;
  v_prev record;
  v_prod_qty numeric;
  v_prod_value numeric;
  v_gl jsonb;
  v_lines jsonb;
BEGIN
  SELECT * INTO v_adj
  FROM public.stock_adjustments
  WHERE id = p_adjustment_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ADJUSTMENT_NOT_FOUND'; END IF;

  v_adj.org_id := COALESCE(v_adj.org_id, v_adj.organization_id);
  PERFORM public.wardah_assert_org_admin(v_adj.org_id);

  IF v_adj.status = 'CANCELLED' THEN
    RETURN jsonb_build_object('success', true, 'duplicate', true, 'adjustment_id', v_adj.id);
  END IF;
  IF v_adj.status <> 'SUBMITTED' THEN RAISE EXCEPTION 'ADJUSTMENT_NOT_SUBMITTED'; END IF;
  IF NULLIF(trim(p_reason), '') IS NULL THEN RAISE EXCEPTION 'CANCELLATION_REASON_REQUIRED'; END IF;

  PERFORM public.wardah_lock_products_for_stock_write(
    v_adj.org_id,
    ARRAY(
      SELECT DISTINCT sle.product_id
      FROM public.stock_ledger_entries sle
      WHERE sle.voucher_type = 'Stock Adjustment'
        AND sle.voucher_id = v_adj.id
        AND COALESCE(sle.is_cancelled, false) = false
      ORDER BY sle.product_id
    )
  );

  -- Fail closed if a later active movement exists; exact restoration is then unsafe.
  FOR v_sle IN
    SELECT * FROM public.stock_ledger_entries
    WHERE voucher_type = 'Stock Adjustment'
      AND voucher_id = v_adj.id
      AND COALESCE(is_cancelled, false) = false
    ORDER BY (entry_seq IS NOT NULL) DESC, COALESCE(entry_seq, 0) DESC, posting_datetime DESC, id DESC
  LOOP
    IF EXISTS (
      SELECT 1 FROM public.stock_ledger_entries later
      WHERE later.org_id = v_adj.org_id
        AND later.product_id = v_sle.product_id
        AND later.warehouse_id = v_sle.warehouse_id
        AND COALESCE(later.is_cancelled, false) = false
        AND later.voucher_id <> v_adj.id
        AND (later.entry_seq IS NOT NULL, COALESCE(later.entry_seq, 0), later.posting_datetime, later.id) > (v_sle.entry_seq IS NOT NULL, COALESCE(v_sle.entry_seq, 0), v_sle.posting_datetime, v_sle.id)
    ) THEN
      RAISE EXCEPTION 'LATER_STOCK_MOVEMENT_EXISTS: product=% warehouse=%',
        v_sle.product_id, v_sle.warehouse_id;
    END IF;

    SELECT qty_after_transaction, valuation_rate, stock_value, stock_queue
    INTO v_prev
    FROM public.stock_ledger_entries prev
    WHERE prev.org_id = v_adj.org_id
      AND prev.product_id = v_sle.product_id
      AND prev.warehouse_id = v_sle.warehouse_id
      AND COALESCE(prev.is_cancelled, false) = false
      AND prev.voucher_id <> v_adj.id
      AND (prev.entry_seq IS NOT NULL, COALESCE(prev.entry_seq, 0), prev.posting_datetime, prev.id) < (v_sle.entry_seq IS NOT NULL, COALESCE(v_sle.entry_seq, 0), v_sle.posting_datetime, v_sle.id)
    ORDER BY (prev.entry_seq IS NOT NULL) DESC, COALESCE(prev.entry_seq, 0) DESC, prev.posting_datetime DESC, prev.id DESC
    LIMIT 1;

    UPDATE public.stock_ledger_entries
    SET is_cancelled = true, modified_at = now(), modified_by = auth.uid()
    WHERE id = v_sle.id;

    UPDATE public.bins
    SET actual_qty = COALESCE(v_prev.qty_after_transaction, 0),
        valuation_rate = COALESCE(v_prev.valuation_rate, 0),
        stock_value = COALESCE(v_prev.stock_value, 0),
        stock_queue = COALESCE(v_prev.stock_queue, '[]'::jsonb),
        updated_at = now()
    WHERE org_id = v_adj.org_id
      AND product_id = v_sle.product_id
      AND warehouse_id = v_sle.warehouse_id;

    INSERT INTO public.stock_ledger_entries (
      voucher_type, voucher_id, voucher_number, product_id, warehouse_id,
      posting_date, actual_qty, qty_after_transaction, incoming_rate, outgoing_rate,
      valuation_rate, stock_value, stock_value_difference, stock_queue,
      batch_no, serial_nos, is_cancelled, docstatus, org_id, created_by
    ) VALUES (
      'Stock Adjustment Reversal', v_adj.id, 'CANCEL-' || v_adj.adjustment_number,
      v_sle.product_id, v_sle.warehouse_id, wardah_internal.org_local_date_212(v_adj.org_id, now()),
      -v_sle.actual_qty, COALESCE(v_prev.qty_after_transaction, 0),
      v_sle.outgoing_rate, v_sle.incoming_rate,
      COALESCE(v_prev.valuation_rate, 0), COALESCE(v_prev.stock_value, 0),
      -v_sle.stock_value_difference, COALESCE(v_prev.stock_queue, '[]'::jsonb),
      v_sle.batch_no, v_sle.serial_nos, false, 1, v_adj.org_id, auth.uid()
    );

    SELECT COALESCE(SUM(actual_qty), 0), COALESCE(SUM(stock_value), 0)
    INTO v_prod_qty, v_prod_value
    FROM public.bins
    WHERE org_id = v_adj.org_id AND product_id = v_sle.product_id;

    UPDATE public.products
    SET stock_quantity = v_prod_qty,
        stock_value = v_prod_value,
        cost_price = CASE WHEN v_prod_qty > 0 THEN v_prod_value / v_prod_qty ELSE cost_price END,
        updated_at = now()
    WHERE id = v_sle.product_id AND org_id = v_adj.org_id;
  END LOOP;

  IF v_adj.canonical_gl_entry_id IS NOT NULL THEN
    SELECT jsonb_agg(jsonb_build_object(
      'line_number', line_number,
      'account_id', account_id,
      'debit', credit,
      'credit', debit,
      'currency_code', COALESCE(currency_code, 'SAR'),
      'description', 'Reversal: ' || COALESCE(description, '')
    ) ORDER BY line_number)
    INTO v_lines
    FROM public.gl_entry_lines
    WHERE entry_id = v_adj.canonical_gl_entry_id;

    IF jsonb_array_length(COALESCE(v_lines, '[]'::jsonb)) >= 2 THEN
      v_gl := public.rpc_create_journal_entry(jsonb_build_object(
        'org_id', v_adj.org_id,
        'entry_date', wardah_internal.org_local_date_212(v_adj.org_id, now()),
        'reference_type', 'Stock Adjustment Reversal',
        'reference_number', 'CANCEL-' || v_adj.adjustment_number,
        'description', 'Reversal: ' || p_reason,
        'idempotency_key', 'stock-adjustment-reversal:' || v_adj.id::text,
        'auto_post', true,
        'lines', v_lines
      ));
    END IF;
  END IF;

  UPDATE public.stock_adjustments
  SET status = 'CANCELLED',
      cancelled_by = auth.uid(),
      cancelled_at = now(),
      cancellation_reason = p_reason,
      canonical_reversal_gl_entry_id = NULLIF(v_gl ->> 'entry_id', '')::uuid,
      updated_by = auth.uid(),
      updated_at = now()
  WHERE id = v_adj.id;

  RETURN jsonb_build_object(
    'success', true,
    'adjustment_id', v_adj.id,
    'reversal_gl_entry_id', NULLIF(v_gl ->> 'entry_id', '')::uuid
  );
END;
$function$

$t216body$);
INSERT INTO t216_bodies VALUES ('writers', 'public.rpc_manual_stock_movement_v2(jsonb)', '5a6dc3f12559771694369b346f9f9e2e', $t216body$CREATE OR REPLACE FUNCTION public.rpc_manual_stock_movement_v2(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_product uuid; v_org uuid; v_warehouse uuid; v_uom uuid;
  v_qty_entered numeric; v_qty_base numeric; v_factor numeric; v_current numeric;
  v_delta numeric; v_rate_entered numeric; v_rate_base numeric;
  v_voucher uuid:=gen_random_uuid(); v_count integer; v_result jsonb;
BEGIN
  v_product:=NULLIF(p_payload->>'product_id','')::uuid;
  v_warehouse:=NULLIF(p_payload->>'warehouse_id','')::uuid;
  v_qty_entered:=COALESCE(NULLIF(p_payload->>'qty_entered','')::numeric,NULLIF(p_payload->>'quantity','')::numeric);
  SELECT org_id,COALESCE(NULLIF(p_payload->>'uom_id','')::uuid,base_uom_id),
         COALESCE(NULLIF(p_payload->>'unit_cost_entered','')::numeric,cost_price,0)
  INTO v_org,v_uom,v_rate_entered FROM public.products WHERE id=v_product;
  IF NOT FOUND THEN RAISE EXCEPTION 'PRODUCT_NOT_FOUND'; END IF;
  PERFORM public.wardah_assert_org_member(v_org);
  IF v_qty_entered IS NULL OR v_qty_entered<0 THEN RAISE EXCEPTION 'INVALID_MOVEMENT_QUANTITY'; END IF;
  PERFORM public.wardah_lock_products_for_stock_write(v_org,ARRAY[v_product]::uuid[]);
  v_factor:=public.wardah_uom_factor(v_org,v_product,v_uom,now());
  v_qty_base:=round(v_qty_entered*v_factor,6); v_rate_base:=round(v_rate_entered/v_factor,6);
  IF v_warehouse IS NULL THEN
    SELECT count(*),min(warehouse_id) INTO v_count,v_warehouse FROM public.bins WHERE org_id=v_org AND product_id=v_product;
    IF v_count<>1 THEN RAISE EXCEPTION 'WAREHOUSE_REQUIRED'; END IF;
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.warehouses WHERE id=v_warehouse AND org_id=v_org) THEN RAISE EXCEPTION 'WAREHOUSE_NOT_FOUND_OR_WRONG_ORG'; END IF;
  SELECT COALESCE(actual_qty,0) INTO v_current FROM public.bins
  WHERE org_id=v_org AND product_id=v_product AND warehouse_id=v_warehouse FOR UPDATE;
  v_current:=COALESCE(v_current,0);
  CASE lower(COALESCE(p_payload->>'movement_type',''))
    WHEN 'in' THEN v_delta:=v_qty_base;
    WHEN 'out' THEN v_delta:=-v_qty_base;
    WHEN 'adjustment' THEN v_delta:=v_qty_base-v_current;
    ELSE RAISE EXCEPTION 'INVALID_MOVEMENT_TYPE';
  END CASE;
  IF v_delta>0 THEN
    v_result:=public.wardah_apply_stock_incoming(v_org,v_product,v_warehouse,v_delta,v_rate_base,
      'Manual Stock Movement',v_voucher,'MAN-'||substr(v_voucher::text,1,8),wardah_internal.org_local_date_212(v_org,now()));
  ELSIF v_delta<0 THEN
    v_result:=public.wardah_apply_stock_outgoing(v_org,v_product,v_warehouse,abs(v_delta),
      'Manual Stock Movement',v_voucher,'MAN-'||substr(v_voucher::text,1,8),wardah_internal.org_local_date_212(v_org,now()));
  ELSE v_result:=jsonb_build_object('applied',false,'reason','NO_CHANGE'); END IF;
  RETURN v_result||jsonb_build_object('uom_atomic',true,'uom_id',v_uom,'qty_entered',v_qty_entered,
    'conversion_factor',v_factor,'base_quantity',v_qty_base,'notes',NULLIF(p_payload->>'notes',''));
END;
$function$

$t216body$);
