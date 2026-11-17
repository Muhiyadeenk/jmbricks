-- ============================================================================
-- JM BRICKS: ALL-IN-ONE DEPLOYMENT & RECONCILIATION MIGRATION
-- Project: vmodpewsgkfrdvwlttci
-- Run this in: Supabase Dashboard -> SQL Editor -> New Query -> Run
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- STEP 1: FIX THE EDIT FLOW
-- ----------------------------------------------------------------------------

-- Add nullable edit_of_sale_item_id to preserve 1:1 link on sale_item_id
ALTER TABLE public.stock_movements 
ADD COLUMN IF NOT EXISTS edit_of_sale_item_id uuid REFERENCES public.sale_items(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_stock_movements_edit_of_sale_item_id 
ON public.stock_movements(edit_of_sale_item_id) 
WHERE edit_of_sale_item_id IS NOT NULL;

-- Create atomic SECURITY DEFINER function public.edit_sale
CREATE OR REPLACE FUNCTION public.edit_sale(
    p_request_id uuid,
    p_sale_id uuid,
    p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_user_id uuid;
    v_user_role text;
    v_is_active boolean;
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
    v_curr_balance numeric;
    v_new_balance numeric;
    v_sale_date date;
    v_receipt_num bigint;
    v_result jsonb;
    v_payload_product_ids uuid[] := '{}';
    v_sale_item_id uuid;
    v_reason text;
BEGIN
    -- Idempotency check via operation_requests
    IF p_request_id IS NOT NULL THEN
        SELECT result INTO v_cached_result
        FROM public.operation_requests
        WHERE id = p_request_id;

        IF FOUND THEN
            RETURN v_cached_result;
        END IF;
    END IF;

    -- Authentication check
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Sign in before recording entries' USING ERRCODE = '42501';
    END IF;

    -- Profile authorization check (owner or staff, active)
    SELECT role, is_active INTO v_user_role, v_is_active
    FROM public.profiles
    WHERE id = v_user_id;

    IF NOT FOUND OR NOT COALESCE(v_is_active, false) OR v_user_role NOT IN ('owner', 'staff') THEN
        RAISE EXCEPTION 'Active profile required' USING ERRCODE = '42501';
    END IF;

    -- Lock and validate existing sale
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

    -- Validate payload structure and items
    IF p_payload IS NULL OR NOT (p_payload ? 'items') OR jsonb_typeof(p_payload->'items') <> 'array' OR jsonb_array_length(p_payload->'items') = 0 THEN
        RAISE EXCEPTION 'Sale must contain at least one item';
    END IF;

    v_new_discount := COALESCE((p_payload->>'discount')::numeric, 0);
    IF v_new_discount < 0 THEN
        RAISE EXCEPTION 'Discount cannot be negative';
    END IF;

    -- Check for duplicate products in payload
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

    -- Check payments received against new total
    SELECT COALESCE(SUM(amount), 0) INTO v_total_paid
    FROM public.customer_payments
    WHERE sale_id = p_sale_id;

    IF v_new_total < v_total_paid THEN
        RAISE EXCEPTION 'Sale total (% %) cannot be less than payments already received (% %)',
            v_new_total, v_sale.currency, v_total_paid, v_sale.currency;
    END IF;

    -- A) Compare old and new quantity for existing products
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
            v_delta := v_orig_item.quantity - v_prod_qty;

            IF v_delta <> 0 THEN
                SELECT balance_after INTO v_curr_balance
                FROM public.stock_movements
                WHERE product_id = v_orig_item.product_id
                ORDER BY posting_number DESC
                LIMIT 1
                FOR UPDATE;

                v_curr_balance := COALESCE(v_curr_balance, 0);
                v_new_balance := v_curr_balance + v_delta;

                IF v_new_balance < 0 THEN
                    RAISE EXCEPTION 'Insufficient stock for % (%). Available: %, requested change: %',
                        v_orig_item.product_code, v_orig_item.product_name, v_curr_balance, v_delta;
                END IF;

                v_reason := 'Sale edit receipt ' || v_receipt_num || ': ' || v_orig_item.product_code || ' qty ' || v_orig_item.quantity || ' -> ' || v_prod_qty;

                INSERT INTO public.stock_movements (
                    id, request_id, product_id, movement_date, movement_type,
                    quantity_change, balance_after, edit_of_sale_item_id, reason, created_by
                ) VALUES (
                    gen_random_uuid(),
                    p_request_id,
                    v_orig_item.product_id,
                    v_sale_date,
                    'adjustment',
                    v_delta,
                    v_new_balance,
                    v_orig_item.id,
                    v_reason,
                    v_user_id
                );
            END IF;

            UPDATE public.sale_items
            SET quantity = v_prod_qty,
                unit_price = v_prod_price,
                line_total = v_prod_qty * v_prod_price
            WHERE id = v_orig_item.id;

        ELSE
            -- Line removed: restore stock
            v_delta := v_orig_item.quantity;

            SELECT balance_after INTO v_curr_balance
            FROM public.stock_movements
            WHERE product_id = v_orig_item.product_id
            ORDER BY posting_number DESC
            LIMIT 1
            FOR UPDATE;

            v_curr_balance := COALESCE(v_curr_balance, 0);
            v_new_balance := v_curr_balance + v_delta;

            v_reason := 'Sale edit receipt ' || v_receipt_num || ': removed line ' || v_orig_item.product_code || ' (restored ' || v_orig_item.quantity || ' bricks)';

            INSERT INTO public.stock_movements (
                id, request_id, product_id, movement_date, movement_type,
                quantity_change, balance_after, edit_of_sale_item_id, reason, created_by
            ) VALUES (
                gen_random_uuid(),
                p_request_id,
                v_orig_item.product_id,
                v_sale_date,
                'adjustment',
                v_delta,
                v_new_balance,
                v_orig_item.id,
                v_reason,
                v_user_id
            );

            IF EXISTS (SELECT 1 FROM public.stock_movements WHERE sale_item_id = v_orig_item.id) THEN
                UPDATE public.sale_items
                SET quantity = 0, unit_price = 0, line_total = 0
                WHERE id = v_orig_item.id;
            ELSE
                DELETE FROM public.sale_items WHERE id = v_orig_item.id;
            END IF;
        END IF;
    END LOOP;

    -- B) Newly added products
    FOR v_item IN 
        SELECT x.product_id, x.quantity, x.price
        FROM jsonb_to_recordset(p_payload->'items') AS x(product_id uuid, quantity numeric, price numeric)
        WHERE x.product_id NOT IN (SELECT product_id FROM public.sale_items WHERE sale_id = p_sale_id)
    LOOP
        SELECT * INTO v_prod FROM public.products WHERE id = v_item.product_id;

        v_delta := -v_item.quantity;

        SELECT balance_after INTO v_curr_balance
        FROM public.stock_movements
        WHERE product_id = v_item.product_id
        ORDER BY posting_number DESC
        LIMIT 1
        FOR UPDATE;

        v_curr_balance := COALESCE(v_curr_balance, 0);
        v_new_balance := v_curr_balance + v_delta;

        IF v_new_balance < 0 THEN
            RAISE EXCEPTION 'Insufficient stock for % (%). Available: %, requested: %',
                v_prod.code, v_prod.name, v_curr_balance, v_item.quantity;
        END IF;

        v_sale_item_id := gen_random_uuid();
        v_reason := 'Sale edit receipt ' || v_receipt_num || ': added ' || v_item.quantity || ' ' || v_prod.code;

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

        INSERT INTO public.stock_movements (
            id, request_id, product_id, movement_date, movement_type,
            quantity_change, balance_after, sale_item_id, reason, created_by
        ) VALUES (
            gen_random_uuid(),
            p_request_id,
            v_prod.id,
            v_sale_date,
            'sale',
            v_delta,
            v_new_balance,
            v_sale_item_id,
            v_reason,
            v_user_id
        );
    END LOOP;

    -- Update sales header
    UPDATE public.sales
    SET sale_date = v_sale_date,
        customer_id = (p_payload->>'contact_id')::uuid,
        customer_name = COALESCE(NULLIF(TRIM(p_payload->>'name'), ''), v_sale.customer_name),
        customer_phone = COALESCE(p_payload->>'phone', v_sale.customer_phone),
        subtotal = v_new_subtotal,
        discount = v_new_discount,
        notes = COALESCE(p_payload->>'notes', '')
    WHERE id = p_sale_id;

    v_result := jsonb_build_object(
        'id', p_sale_id,
        'receipt_number', v_receipt_num,
        'total', v_new_total,
        'subtotal', v_new_subtotal,
        'discount', v_new_discount,
        'outstanding', GREATEST(0, v_new_total - v_total_paid)
    );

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


-- ----------------------------------------------------------------------------
-- STEP 2: LOCK DOWN SECURITY
-- ----------------------------------------------------------------------------

DROP POLICY IF EXISTS "Allow anon all on sales" ON public.sales;
DROP POLICY IF EXISTS "Allow anon all on sale_items" ON public.sale_items;
DROP POLICY IF EXISTS "Allow anon all on stock_movements" ON public.stock_movements;
DROP POLICY IF EXISTS "Allow anon all on purchases" ON public.purchases;
DROP POLICY IF EXISTS "Allow anon all on purchase_items" ON public.purchase_items;
DROP POLICY IF EXISTS "Allow anon all on customer_payments" ON public.customer_payments;
DROP POLICY IF EXISTS "Allow anon all on supplier_payments" ON public.supplier_payments;
DROP POLICY IF EXISTS "Allow anon all on expenses" ON public.expenses;
DROP POLICY IF EXISTS "Allow anon all on production_sessions" ON public.production_sessions;
DROP POLICY IF EXISTS "Allow anon all on production_entries" ON public.production_entries;
DROP POLICY IF EXISTS "Allow anon all on operation_requests" ON public.operation_requests;

REVOKE ALL ON public.sales, public.sale_items, public.stock_movements, public.purchases,
              public.purchase_items, public.customer_payments, public.supplier_payments,
              public.expenses, public.production_sessions, public.production_entries,
              public.operation_requests FROM anon;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.sales, public.sale_items, public.stock_movements,
                                          public.purchases, public.purchase_items, public.customer_payments,
                                          public.supplier_payments, public.expenses, public.production_sessions,
                                          public.production_entries, public.operation_requests FROM authenticated;

GRANT SELECT ON public.sales, public.sale_items, public.stock_movements, public.purchases,
                public.purchase_items, public.customer_payments, public.supplier_payments,
                public.expenses, public.production_sessions, public.production_entries,
                public.operation_requests TO authenticated;

-- Attach immutability trigger on stock_movements using private.prevent_stock_history_edit
DROP TRIGGER IF EXISTS trg_prevent_stock_history_edit ON public.stock_movements;
CREATE TRIGGER trg_prevent_stock_history_edit
BEFORE UPDATE OR DELETE ON public.stock_movements
FOR EACH ROW
EXECUTE FUNCTION private.prevent_stock_history_edit();

-- Ensure RLS is active on all transaction tables (Supabase Security Advisor requirement)
ALTER TABLE public.sales ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sale_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.expenses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.operation_requests ENABLE ROW LEVEL SECURITY;


-- ----------------------------------------------------------------------------
-- STEP 3: POST RECONCILIATION ADJUSTMENTS ON JM-5 (-990)
-- ----------------------------------------------------------------------------

DO $$
DECLARE
    v_owner_id uuid := '631e8bd7-7f52-4119-bade-caa73a851f1d';
    v_jm5_id uuid := '29bb567f-8867-407f-9172-2e64040e2264';
    v_today date := CURRENT_DATE;
BEGIN
    -- Set session auth context so execute_operation recognizes the active owner
    PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
    PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', v_owner_id, 'role', 'authenticated')::text, true);

    -- 1. Receipt 19 (Kk manu): -150
    PERFORM public.execute_operation(
        'adjustment',
        gen_random_uuid(),
        jsonb_build_object(
            'product_id', v_jm5_id,
            'direction', 'remove',
            'quantity', 150,
            'date', v_today,
            'reason', 'Correct undeducted sale edit, receipt 19',
            'currency', 'INR'
        )
    );

    -- 2. Receipt 33 (kakkadampuram 856): -240
    PERFORM public.execute_operation(
        'adjustment',
        gen_random_uuid(),
        jsonb_build_object(
            'product_id', v_jm5_id,
            'direction', 'remove',
            'quantity', 240,
            'date', v_today,
            'reason', 'Correct undeducted sale edit, receipt 33',
            'currency', 'INR'
        )
    );

    -- 3. Receipt 41 (musthafa capital): -600
    PERFORM public.execute_operation(
        'adjustment',
        gen_random_uuid(),
        jsonb_build_object(
            'product_id', v_jm5_id,
            'direction', 'remove',
            'quantity', 600,
            'date', v_today,
            'reason', 'Correct undeducted sale edit, receipt 41',
            'currency', 'INR'
        )
    );
END $$;


-- ----------------------------------------------------------------------------
-- STEP 4: RECONCILIATION VERIFICATION VIEWS
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW public.v_reconciliation_sale_items AS
SELECT
    si.id AS sale_item_id,
    s.id AS sale_id,
    s.receipt_number,
    s.sale_date,
    p.id AS product_id,
    p.code AS product_code,
    p.name AS product_name,
    si.quantity AS sale_item_quantity,
    COALESCE(SUM(-sm.quantity_change), 0) AS net_stock_deducted,
    si.quantity - COALESCE(SUM(-sm.quantity_change), 0) AS discrepancy
FROM public.sale_items si
JOIN public.sales s ON s.id = si.sale_id AND s.deleted_at IS NULL
JOIN public.products p ON p.id = si.product_id
LEFT JOIN public.stock_movements sm ON (sm.sale_item_id = si.id OR sm.edit_of_sale_item_id = si.id)
GROUP BY si.id, s.id, s.receipt_number, s.sale_date, p.id, p.code, p.name, si.quantity
HAVING si.quantity <> COALESCE(SUM(-sm.quantity_change), 0);

CREATE OR REPLACE VIEW public.v_reconciliation_product_balances AS
WITH latest_movements AS (
    SELECT DISTINCT ON (product_id)
        product_id,
        balance_after AS ledger_balance,
        posting_number
    FROM public.stock_movements
    ORDER BY product_id, posting_number DESC
),
active_sales AS (
    SELECT 
        si.product_id,
        COALESCE(SUM(si.quantity), 0) AS total_sold_active
    FROM public.sale_items si
    JOIN public.sales s ON s.id = si.sale_id AND s.deleted_at IS NULL
    GROUP BY si.product_id
),
production_movements AS (
    SELECT 
        sm.product_id,
        COALESCE(SUM(CASE WHEN sm.quantity_change > 0 THEN sm.quantity_change ELSE 0 END), 0) AS total_produced,
        COALESCE(SUM(CASE WHEN sm.quantity_change < 0 AND sm.reversal_of IS NOT NULL THEN sm.quantity_change ELSE 0 END), 0) AS production_reversals
    FROM public.stock_movements sm
    WHERE sm.production_session_id IS NOT NULL 
       OR sm.reason ILIKE 'Production%'
    GROUP BY sm.product_id
),
purchase_items_active AS (
    SELECT 
        pi.product_id,
        COALESCE(SUM(pi.quantity), 0) AS total_purchased
    FROM public.purchase_items pi
    JOIN public.purchases pu ON pu.id = pi.purchase_id AND pu.deleted_at IS NULL
    GROUP BY pi.product_id
),
raw_material_consumption AS (
    SELECT 
        sm.product_id,
        COALESCE(SUM(sm.quantity_change), 0) AS total_consumed
    FROM public.stock_movements sm
    WHERE sm.quantity_change < 0 
      AND (sm.production_session_id IS NOT NULL OR sm.reason ILIKE '%production%' OR sm.reason ILIKE '%consumed%')
    GROUP BY sm.product_id
),
other_adjustments AS (
    SELECT 
        sm.product_id,
        COALESCE(SUM(sm.quantity_change), 0) AS other_adjustments
    FROM public.stock_movements sm
    WHERE sm.movement_type = 'adjustment'
      AND sm.production_session_id IS NULL
      AND (sm.reason IS NULL OR (NOT sm.reason ILIKE 'Production%' AND NOT sm.reason ILIKE '%Delete sales%'))
      AND sm.edit_of_sale_item_id IS NULL
      AND sm.reversal_of IS NULL
    GROUP BY sm.product_id
)
SELECT 
    p.id AS product_id,
    p.code AS product_code,
    p.name AS product_name,
    p.kind,
    COALESCE(lm.ledger_balance, 0) AS ledger_balance,
    CASE 
        WHEN p.kind = 'finished_brick' THEN
            COALESCE(prod.total_produced + prod.production_reversals, 0) - COALESCE(sa.total_sold_active, 0) + COALESCE(adj.other_adjustments, 0)
        ELSE
            COALESCE(pur.total_purchased, 0) + COALESCE(rmc.total_consumed, 0) + COALESCE(adj.other_adjustments, 0)
    END AS expected_balance,
    COALESCE(lm.ledger_balance, 0) - (
        CASE 
            WHEN p.kind = 'finished_brick' THEN
                COALESCE(prod.total_produced + prod.production_reversals, 0) - COALESCE(sa.total_sold_active, 0) + COALESCE(adj.other_adjustments, 0)
            ELSE
                COALESCE(pur.total_purchased, 0) + COALESCE(rmc.total_consumed, 0) + COALESCE(adj.other_adjustments, 0)
        END
    ) AS discrepancy
FROM public.products p
LEFT JOIN latest_movements lm ON lm.product_id = p.id
LEFT JOIN active_sales sa ON sa.product_id = p.id
LEFT JOIN production_movements prod ON prod.product_id = p.id
LEFT JOIN purchase_items_active pur ON pur.product_id = p.id
LEFT JOIN raw_material_consumption rmc ON rmc.product_id = p.id
LEFT JOIN other_adjustments adj ON adj.product_id = p.id
WHERE COALESCE(lm.ledger_balance, 0) <> (
    CASE 
        WHEN p.kind = 'finished_brick' THEN
            COALESCE(prod.total_produced + prod.production_reversals, 0) - COALESCE(sa.total_sold_active, 0) + COALESCE(adj.other_adjustments, 0)
        ELSE
            COALESCE(pur.total_purchased, 0) + COALESCE(rmc.total_consumed, 0) + COALESCE(adj.other_adjustments, 0)
    END
);

GRANT SELECT ON public.v_reconciliation_sale_items TO authenticated;
GRANT SELECT ON public.v_reconciliation_product_balances TO authenticated;

COMMIT;
