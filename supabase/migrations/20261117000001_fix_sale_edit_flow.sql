-- ============================================================================
-- Migration 1: Fix Sale Edit Flow (Atomic SECURITY DEFINER RPC)
-- File: supabase/migrations/20261117000001_fix_sale_edit_flow.sql
-- ============================================================================

-- 1. Ensure private.move_stock function supports adjustment movements with reasons
CREATE OR REPLACE FUNCTION private.move_stock(
    p_product_id uuid,
    p_quantity_change numeric,
    p_movement_date date,
    p_movement_type text,
    p_reason text DEFAULT NULL,
    p_request_id uuid DEFAULT NULL,
    p_sale_item_id uuid DEFAULT NULL,
    p_created_by uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_curr_balance numeric;
    v_new_balance numeric;
    v_movement_id uuid := gen_random_uuid();
    v_user_id uuid := COALESCE(p_created_by, auth.uid());
BEGIN
    -- Lock latest stock balance for product
    SELECT balance_after INTO v_curr_balance
    FROM public.stock_movements
    WHERE product_id = p_product_id
    ORDER BY posting_number DESC
    LIMIT 1
    FOR UPDATE;

    v_curr_balance := COALESCE(v_curr_balance, 0);
    v_new_balance := v_curr_balance + p_quantity_change;

    IF v_new_balance < 0 THEN
        RAISE EXCEPTION 'Insufficient stock. Available: %, requested change: %', v_curr_balance, p_quantity_change;
    END IF;

    INSERT INTO public.stock_movements (
        id, request_id, product_id, movement_date, movement_type,
        quantity_change, balance_after, sale_item_id, reason, created_by
    ) VALUES (
        v_movement_id, p_request_id, p_product_id, p_movement_date, p_movement_type,
        p_quantity_change, v_new_balance, p_sale_item_id, p_reason, v_user_id
    );

    RETURN v_movement_id;
END;
$$;

-- 2. Create the edit_sale function with set search_path = ''
CREATE OR REPLACE FUNCTION public.edit_sale(
    p_request_id uuid,
    p_sale_id uuid,
    p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_user_id uuid;
    v_user_role text;
    v_is_active boolean;
    v_costing_confirmed boolean;
    v_biz_currency text;
    v_sale RECORD;
    v_cached_result jsonb;
    v_item RECORD;
    v_orig_item RECORD;
    v_new_subtotal numeric := 0;
    v_new_discount numeric := 0;
    v_new_total numeric := 0;
    v_total_paid numeric := 0;
    v_prod RECORD;
    v_prod_qty numeric;
    v_prod_price numeric;
    v_delta numeric;
    v_sale_date date;
    v_receipt_num bigint;
    v_result jsonb;
    v_payload_product_ids uuid[] := '{}';
    v_sale_item_id uuid;
    v_reason text;
BEGIN
    -- 1. Idempotency check via operation_requests
    IF p_request_id IS NOT NULL THEN
        SELECT result INTO v_cached_result
        FROM public.operation_requests
        WHERE id = p_request_id;

        IF FOUND THEN
            RETURN v_cached_result;
        END IF;
    END IF;

    -- 2. Authentication check (same as execute_operation_legacy)
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Sign in before recording entries' USING ERRCODE = '42501';
    END IF;

    -- 3. Profile authorization check (active owner/staff profile)
    SELECT role, is_active INTO v_user_role, v_is_active
    FROM public.profiles
    WHERE id = v_user_id;

    IF NOT FOUND OR NOT COALESCE(v_is_active, false) OR v_user_role NOT IN ('owner', 'staff') THEN
        RAISE EXCEPTION 'Active profile required' USING ERRCODE = '42501';
    END IF;

    -- 4. Costing confirmed & currency match checks (from execute_operation_legacy)
    SELECT costing_confirmed, currency INTO v_costing_confirmed, v_biz_currency
    FROM public.business_settings
    WHERE id = true;

    IF NOT COALESCE(v_costing_confirmed, false) THEN
        RAISE EXCEPTION 'Inventory costing method must be confirmed before editing operations';
    END IF;

    IF p_payload ? 'currency' AND p_payload->>'currency' <> '' AND p_payload->>'currency' <> v_biz_currency THEN
        RAISE EXCEPTION 'Currency mismatch: sale is in %, business currency is %', p_payload->>'currency', v_biz_currency;
    END IF;

    -- 5. Lock and validate existing sale
    SELECT * INTO v_sale
    FROM public.sales
    WHERE id = p_sale_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Sale record not found: %', p_sale_id;
    END IF;

    IF v_sale.deleted_at IS NOT NULL THEN
        RAISE EXCEPTION 'Cannot edit a deleted sale (receipt #%)', v_sale.receipt_number;
    END IF;

    v_receipt_num := v_sale.receipt_number;
    v_sale_date := COALESCE((p_payload->>'date')::date, v_sale.sale_date);

    -- 6. Validate payload structure and items
    IF p_payload IS NULL OR NOT (p_payload ? 'items') OR jsonb_typeof(p_payload->'items') <> 'array' OR jsonb_array_length(p_payload->'items') = 0 THEN
        RAISE EXCEPTION 'Sale must contain at least one item';
    END IF;

    v_new_discount := COALESCE((p_payload->>'discount')::numeric, 0);
    IF v_new_discount < 0 THEN
        RAISE EXCEPTION 'Discount cannot be negative';
    END IF;

    -- Validate each item (finished_brick only, no duplicate products, valid integer quantities for brick units)
    FOR v_item IN SELECT * FROM jsonb_to_recordset(p_payload->'items') AS x(product_id uuid, quantity numeric, price numeric)
    LOOP
        IF v_item.product_id IS NULL THEN
            RAISE EXCEPTION 'Each sale item must have a valid product_id';
        END IF;

        IF v_item.product_id = ANY(v_payload_product_ids) THEN
            RAISE EXCEPTION 'Duplicate product in sale items: %', v_item.product_id;
        END IF;
        v_payload_product_ids := array_append(v_payload_product_ids, v_item.product_id);

        SELECT * INTO v_prod FROM public.products WHERE id = v_item.product_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Product not found: %', v_item.product_id;
        END IF;
        IF NOT v_prod.is_active THEN
            RAISE EXCEPTION 'Product % is not active', v_prod.name;
        END IF;
        IF v_prod.kind <> 'finished_brick' THEN
            RAISE EXCEPTION 'Only finished bricks can be sold on a sales bill (found %: %)', v_prod.kind, v_prod.name;
        END IF;

        IF v_item.quantity IS NULL OR v_item.quantity <= 0 THEN
            RAISE EXCEPTION 'Quantity for % must be greater than zero', v_prod.name;
        END IF;

        IF v_prod.unit IN ('brick', 'piece', 'bag') AND round(v_item.quantity) <> v_item.quantity THEN
            RAISE EXCEPTION 'Quantity for % must be an integer whole unit', v_prod.name;
        END IF;

        IF v_item.price IS NULL OR v_item.price < 0 THEN
            RAISE EXCEPTION 'Price for % cannot be negative', v_prod.name;
        END IF;

        v_new_subtotal := v_new_subtotal + (v_item.quantity * v_item.price);
    END LOOP;

    v_new_total := v_new_subtotal - v_new_discount;
    IF v_new_total < 0 THEN
        RAISE EXCEPTION 'Discount (% %) exceeds subtotal (% %)', v_new_discount, v_sale.currency, v_new_subtotal, v_sale.currency;
    END IF;

    -- 7. Check payments received against new total (refuse edit if total < payments)
    SELECT COALESCE(SUM(amount), 0) INTO v_total_paid
    FROM public.customer_payments
    WHERE sale_id = p_sale_id;

    IF v_new_total < v_total_paid THEN
        RAISE EXCEPTION 'Sale total (% %) cannot be less than payments already received (% %)',
            v_new_total, v_sale.currency, v_total_paid, v_sale.currency;
    END IF;

    -- 8. Compare old vs new quantity per product and post only the DIFFERENCE through private.move_stock()
    -- Negative delta when quantity goes up or line added; positive delta when quantity goes down or line removed.
    -- Type 'adjustment' with reason 'Sale edit receipt N'.

    -- A) Existing products on the sale
    FOR v_orig_item IN 
        SELECT si.*, p.code AS product_code, p.name AS product_name 
        FROM public.sale_items si
        JOIN public.products p ON p.id = si.product_id
        WHERE si.sale_id = p_sale_id
        FOR UPDATE
    LOOP
        SELECT x.quantity, x.price INTO v_prod_qty, v_prod_price
        FROM jsonb_to_recordset(p_payload->'items') AS x(product_id uuid, quantity numeric, price numeric)
        WHERE x.product_id = v_orig_item.product_id;

        IF FOUND THEN
            -- Product retained. Calculate difference
            v_delta := v_orig_item.quantity - v_prod_qty;

            IF v_delta <> 0 THEN
                v_reason := 'Sale edit receipt ' || v_receipt_num;

                -- Post difference through private.move_stock()
                PERFORM private.move_stock(
                    v_orig_item.product_id,
                    v_delta,
                    v_sale_date,
                    'adjustment',
                    v_reason,
                    p_request_id,
                    NULL, -- sale_item_id is unique; edit differences are posted as adjustments
                    v_user_id
                );
            END IF;

            -- Update sale_items record in-place to preserve 1:1 foreign key integrity
            UPDATE public.sale_items
            SET quantity = v_prod_qty,
                unit_price = v_prod_price,
                line_total = v_prod_qty * v_prod_price
            WHERE id = v_orig_item.id;

        ELSE
            -- Line removed: restore stock (+v_orig_item.quantity)
            v_delta := v_orig_item.quantity;
            v_reason := 'Sale edit receipt ' || v_receipt_num;

            PERFORM private.move_stock(
                v_orig_item.product_id,
                v_delta,
                v_sale_date,
                'adjustment',
                v_reason,
                p_request_id,
                NULL,
                v_user_id
            );

            -- Keep row with quantity = 0 if referenced by original movement, else delete
            IF EXISTS (SELECT 1 FROM public.stock_movements WHERE sale_item_id = v_orig_item.id) THEN
                UPDATE public.sale_items
                SET quantity = 0, unit_price = 0, line_total = 0
                WHERE id = v_orig_item.id;
            ELSE
                DELETE FROM public.sale_items WHERE id = v_orig_item.id;
            END IF;
        END IF;
    END LOOP;

    -- B) Brand new products added in this edit
    FOR v_item IN 
        SELECT x.product_id, x.quantity, x.price
        FROM jsonb_to_recordset(p_payload->'items') AS x(product_id uuid, quantity numeric, price numeric)
        WHERE x.product_id NOT IN (SELECT product_id FROM public.sale_items WHERE sale_id = p_sale_id)
    LOOP
        SELECT * INTO v_prod FROM public.products WHERE id = v_item.product_id;

        v_delta := -v_item.quantity;
        v_sale_item_id := gen_random_uuid();
        v_reason := 'Sale edit receipt ' || v_receipt_num;

        -- Insert new sale_items row
        INSERT INTO public.sale_items (
            id, sale_id, product_id, product_name, product_code, size_label,
            quantity, unit_price, line_total, cost_method
        ) VALUES (
            v_sale_item_id,
            p_sale_id,
            v_prod.id,
            v_prod.name,
            v_prod.code,
            COALESCE(v_prod.size_label, v_prod.brick_size || '-inch'),
            v_item.quantity,
            v_item.price,
            v_item.quantity * v_item.price,
            'moving_weighted_average'
        );

        -- Post stock deduction via private.move_stock() as adjustment
        PERFORM private.move_stock(
            v_prod.id,
            v_delta,
            v_sale_date,
            'adjustment',
            v_reason,
            p_request_id,
            NULL,
            v_user_id
        );
    END LOOP;

    -- 9. Update sales header
    UPDATE public.sales
    SET sale_date = v_sale_date,
        customer_id = (p_payload->>'contact_id')::uuid,
        customer_name = COALESCE(NULLIF(TRIM(p_payload->>'name'), ''), v_sale.customer_name),
        customer_phone = COALESCE(p_payload->>'phone', v_sale.customer_phone),
        subtotal = v_new_subtotal,
        discount = v_new_discount,
        notes = COALESCE(p_payload->>'notes', '')
    WHERE id = p_sale_id;

    -- 10. Prepare return result
    v_result := jsonb_build_object(
        'id', p_sale_id,
        'receipt_number', v_receipt_num,
        'total', v_new_total,
        'subtotal', v_new_subtotal,
        'discount', v_new_discount,
        'outstanding', GREATEST(0, v_new_total - v_total_paid)
    );

    -- 11. Idempotency logging to operation_requests
    IF p_request_id IS NOT NULL THEN
        INSERT INTO public.operation_requests (id, actor_id, kind, payload, result, created_at)
        VALUES (
            p_request_id,
            v_user_id,
            'edit_sale',
            jsonb_build_object('sale_id', p_sale_id, 'payload', p_payload),
            v_result,
            now()
        );
    END IF;

    RETURN v_result;
END;
$$;

GRANT EXECUTE ON FUNCTION public.edit_sale(uuid, uuid, jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.edit_sale(uuid, uuid, jsonb) FROM anon;
