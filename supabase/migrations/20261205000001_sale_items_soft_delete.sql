-- ============================================================================
-- Fix `positive_quantity_check` when removing or replacing items in edit_sale:
-- Never write `quantity = 0` to public.sale_items (domain positive_quantity > 0).
-- Add nullable `deleted_at timestamptz` to public.sale_items so items linked
-- to immutable stock_movements can be cleanly soft-deleted while preserving
-- positive quantity and full ledger immutability.
-- ============================================================================

ALTER TABLE public.sale_items
ADD COLUMN IF NOT EXISTS deleted_at timestamptz;

CREATE INDEX IF NOT EXISTS sale_items_active_idx
ON public.sale_items (sale_id)
WHERE deleted_at IS NULL;

CREATE OR REPLACE FUNCTION public.edit_sale(p_request_id uuid, p_sale_id uuid, p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    v_new_paid numeric := 0;
    v_payment_count integer := 0;
    v_payment_method text;
    v_prod RECORD;
    v_prod_id uuid;
    v_prod_qty numeric;
    v_prod_price numeric;
    v_prod_delivery_date date;
    v_prod_delivery_location text;
    v_delta numeric;
    v_curr_balance numeric;
    v_curr_value numeric;
    v_new_balance numeric;
    v_new_value numeric;
    v_used_cost numeric;
    v_sale_date date;
    v_receipt_num bigint;
    v_result jsonb;
    v_payload_item_ids uuid[] := '{}';
    v_matched_orig_ids uuid[] := '{}';
    v_sale_item_id uuid;
    v_reason text;
BEGIN
    IF p_request_id IS NOT NULL THEN
        SELECT result INTO v_cached_result
        FROM public.operation_requests
        WHERE id = p_request_id;

        IF FOUND THEN
            RETURN v_cached_result;
        END IF;
    END IF;

    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Sign in before recording entries' USING ERRCODE = '42501';
    END IF;

    SELECT role, is_active INTO v_user_role, v_is_active
    FROM public.profiles
    WHERE id = v_user_id;

    IF NOT FOUND OR NOT COALESCE(v_is_active, false) OR v_user_role NOT IN ('owner', 'staff') THEN
        RAISE EXCEPTION 'Active profile required' USING ERRCODE = '42501';
    END IF;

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

    IF p_payload IS NULL OR NOT (p_payload ? 'items') OR jsonb_typeof(p_payload->'items') <> 'array' OR jsonb_array_length(p_payload->'items') = 0 THEN
        RAISE EXCEPTION 'Sale must contain at least one item';
    END IF;

    v_new_discount := COALESCE(NULLIF(TRIM(p_payload->>'discount'), '')::numeric, 0);
    IF v_new_discount < 0 THEN
        RAISE EXCEPTION 'Discount cannot be negative';
    END IF;

    -- Validate all payload items (duplicate product_id lines are intentionally allowed)
    FOR v_item IN
        SELECT
            nullif(trim(x.id), '')::uuid AS id,
            x.product_id,
            x.quantity,
            x.price
        FROM jsonb_to_recordset(p_payload->'items') AS x(id text, product_id uuid, quantity numeric, price numeric, delivery_date text, delivery_location text)
    LOOP
        IF v_item.product_id IS NULL THEN
            RAISE EXCEPTION 'Each sale item must have a valid product_id';
        END IF;

        IF v_item.id IS NOT NULL THEN
            IF v_item.id = ANY(v_payload_item_ids) THEN
                RAISE EXCEPTION 'Duplicate sale item id in payload: %', v_item.id;
            END IF;
            v_payload_item_ids := array_append(v_payload_item_ids, v_item.id);
        END IF;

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

        v_new_subtotal := v_new_subtotal + round(v_item.quantity * v_item.price, 2);
    END LOOP;

    v_new_total := v_new_subtotal - v_new_discount;
    IF v_new_total < 0 THEN
        RAISE EXCEPTION 'Discount (% %) exceeds subtotal (% %)', v_new_discount, v_sale.currency, v_new_subtotal, v_sale.currency;
    END IF;

    SELECT COUNT(*), COALESCE(SUM(amount), 0)
    INTO v_payment_count, v_total_paid
    FROM public.customer_payments
    WHERE sale_id = p_sale_id;

    IF p_payload ? 'paid' THEN
        v_new_paid := COALESCE(NULLIF(TRIM(p_payload->>'paid'), '')::numeric, 0);
        IF v_new_paid < 0 THEN
            RAISE EXCEPTION 'Amount paid cannot be negative';
        END IF;
        IF v_new_paid > v_new_total THEN
            RAISE EXCEPTION 'Amount paid (% %) cannot exceed sale total (% %)',
                v_new_paid, v_sale.currency, v_new_total, v_sale.currency;
        END IF;
        IF v_payment_count > 1 AND v_new_paid < v_total_paid THEN
            RAISE EXCEPTION 'Cannot reduce total paid below prior recorded installments (% %) when multiple payments exist',
                v_total_paid, v_sale.currency;
        END IF;
    ELSE
        v_new_paid := v_total_paid;
        IF v_new_total < v_total_paid THEN
            RAISE EXCEPTION 'Sale total (% %) cannot be less than payments already received (% %)',
                v_new_total, v_sale.currency, v_total_paid, v_sale.currency;
        END IF;
    END IF;

    -- A) Process active existing sale_items matched strictly by sale_items.id
    FOR v_orig_item IN
        SELECT si.*, p.code AS product_code, p.name AS product_name
        FROM public.sale_items si
        JOIN public.products p ON p.id = si.product_id
        WHERE si.sale_id = p_sale_id
          AND si.deleted_at IS NULL
        ORDER BY si.created_at, si.id
        FOR UPDATE
    LOOP
        SELECT
            x.product_id,
            x.quantity,
            x.price,
            nullif(trim(x.delivery_date), '')::date,
            nullif(trim(x.delivery_location), '')
        INTO v_prod_id, v_prod_qty, v_prod_price, v_prod_delivery_date, v_prod_delivery_location
        FROM jsonb_to_recordset(p_payload->'items') AS x(id text, product_id uuid, quantity numeric, price numeric, delivery_date text, delivery_location text)
        WHERE nullif(trim(x.id), '')::uuid = v_orig_item.id;

        IF FOUND AND v_prod_id = v_orig_item.product_id THEN
            v_matched_orig_ids := array_append(v_matched_orig_ids, v_orig_item.id);
            v_delta := v_orig_item.quantity - v_prod_qty;

            IF v_delta <> 0 THEN
                SELECT balance_after, inventory_value_after
                INTO v_curr_balance, v_curr_value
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

                IF v_delta < 0 THEN
                    IF v_curr_value IS NULL OR v_curr_balance <= 0 THEN
                        v_used_cost := v_orig_item.unit_cost;
                        v_new_value := NULL;
                    ELSE
                        v_used_cost := round(v_curr_value / v_curr_balance, 6);
                        v_new_value := GREATEST(0, v_curr_value + (v_delta * v_used_cost));
                    END IF;
                ELSE
                    v_used_cost := v_orig_item.unit_cost;
                    IF v_curr_value IS NULL OR v_used_cost IS NULL THEN
                        v_new_value := NULL;
                    ELSE
                        v_new_value := v_curr_value + (v_delta * v_used_cost);
                    END IF;
                END IF;
                IF v_new_balance = 0 THEN
                    v_new_value := 0;
                END IF;

                v_reason := 'Sale edit receipt ' || v_receipt_num || ': ' || v_orig_item.product_code || ' qty ' || v_orig_item.quantity || ' -> ' || v_prod_qty;

                INSERT INTO public.stock_movements (
                    id, request_id, product_id, movement_date, movement_type,
                    quantity_change, unit_cost, balance_after, inventory_value_after,
                    edit_of_sale_item_id, reason, created_by
                ) VALUES (
                    gen_random_uuid(),
                    gen_random_uuid(),
                    v_orig_item.product_id,
                    v_sale_date,
                    'adjustment',
                    v_delta,
                    v_used_cost,
                    v_new_balance,
                    v_new_value,
                    v_orig_item.id,
                    v_reason,
                    v_user_id
                );
            END IF;

            UPDATE public.sale_items
            SET quantity = v_prod_qty,
                unit_price = v_prod_price,
                delivery_date = v_prod_delivery_date,
                delivery_location = v_prod_delivery_location
            WHERE id = v_orig_item.id;

        ELSE
            -- Line removed OR brick size changed: restore full prior quantity to stock
            v_delta := v_orig_item.quantity;

            SELECT balance_after, inventory_value_after
            INTO v_curr_balance, v_curr_value
            FROM public.stock_movements
            WHERE product_id = v_orig_item.product_id
            ORDER BY posting_number DESC
            LIMIT 1
            FOR UPDATE;

            v_curr_balance := COALESCE(v_curr_balance, 0);
            v_new_balance := v_curr_balance + v_delta;
            v_used_cost := v_orig_item.unit_cost;
            IF v_curr_value IS NULL OR v_used_cost IS NULL THEN
                v_new_value := NULL;
            ELSE
                v_new_value := v_curr_value + (v_delta * v_used_cost);
            END IF;

            v_reason := 'Sale edit receipt ' || v_receipt_num || ': removed line ' || v_orig_item.product_code || ' (restored ' || v_orig_item.quantity || ' bricks)';

            INSERT INTO public.stock_movements (
                id, request_id, product_id, movement_date, movement_type,
                quantity_change, unit_cost, balance_after, inventory_value_after,
                edit_of_sale_item_id, reason, created_by
            ) VALUES (
                gen_random_uuid(),
                gen_random_uuid(),
                v_orig_item.product_id,
                v_sale_date,
                'adjustment',
                v_delta,
                v_used_cost,
                v_new_balance,
                v_new_value,
                v_orig_item.id,
                v_reason,
                v_user_id
            );

            IF EXISTS (
                SELECT 1 FROM public.stock_movements
                WHERE sale_item_id = v_orig_item.id OR edit_of_sale_item_id = v_orig_item.id
            ) THEN
                -- Soft-delete while keeping positive_quantity (> 0) intact
                UPDATE public.sale_items
                SET deleted_at = now()
                WHERE id = v_orig_item.id;
            ELSE
                DELETE FROM public.sale_items WHERE id = v_orig_item.id;
            END IF;
        END IF;
    END LOOP;

    -- B) Newly added lines (or lines whose product_id changed)
    FOR v_item IN
        SELECT
            x.product_id,
            x.quantity,
            x.price,
            nullif(trim(x.delivery_date), '')::date AS delivery_date,
            nullif(trim(x.delivery_location), '') AS delivery_location
        FROM jsonb_to_recordset(p_payload->'items') AS x(id text, product_id uuid, quantity numeric, price numeric, delivery_date text, delivery_location text)
        WHERE nullif(trim(x.id), '')::uuid IS NULL
           OR NOT (nullif(trim(x.id), '')::uuid = ANY(v_matched_orig_ids))
    LOOP
        SELECT * INTO v_prod FROM public.products WHERE id = v_item.product_id;

        v_delta := -v_item.quantity;

        SELECT balance_after, inventory_value_after
        INTO v_curr_balance, v_curr_value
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

        IF v_curr_value IS NULL OR v_curr_balance <= 0 THEN
            v_used_cost := v_prod.production_cost;
            v_new_value := NULL;
        ELSE
            v_used_cost := round(v_curr_value / v_curr_balance, 6);
            v_new_value := GREATEST(0, v_curr_value + (v_delta * v_used_cost));
        END IF;
        IF v_new_balance = 0 THEN
            v_new_value := 0;
        END IF;

        v_sale_item_id := gen_random_uuid();
        v_reason := 'Sale edit receipt ' || v_receipt_num || ': added ' || v_item.quantity || ' ' || v_prod.code;

        INSERT INTO public.sale_items (
            id, sale_id, product_id, product_name, product_code, size_label,
            quantity, unit_price, unit_cost, cost_method, delivery_date, delivery_location
        ) VALUES (
            v_sale_item_id,
            p_sale_id,
            v_prod.id,
            v_prod.name,
            v_prod.code,
            COALESCE(v_prod.size_label, v_prod.brick_size || '-inch'),
            v_item.quantity,
            v_item.price,
            v_used_cost,
            'moving_weighted_average',
            v_item.delivery_date,
            v_item.delivery_location
        );

        INSERT INTO public.stock_movements (
            id, request_id, product_id, movement_date, movement_type,
            quantity_change, unit_cost, balance_after, inventory_value_after,
            sale_item_id, reason, created_by
        ) VALUES (
            gen_random_uuid(),
            gen_random_uuid(),
            v_prod.id,
            v_sale_date,
            'sale',
            v_delta,
            v_used_cost,
            v_new_balance,
            v_new_value,
            v_sale_item_id,
            v_reason,
            v_user_id
        );
    END LOOP;

    IF p_payload ? 'paid' THEN
        v_payment_method := private.payment_method(COALESCE(NULLIF(TRIM(p_payload->>'payment_method'), ''), 'cash'));
        IF v_payment_count = 0 THEN
            IF v_new_paid > 0 THEN
                INSERT INTO public.customer_payments (
                    id, request_id, sale_id, payment_date, amount, payment_method, created_by
                ) VALUES (
                    gen_random_uuid(), gen_random_uuid(), p_sale_id, v_sale_date, v_new_paid, v_payment_method, v_user_id
                );
            END IF;
        ELSIF v_payment_count = 1 THEN
            IF v_new_paid > 0 THEN
                UPDATE public.customer_payments
                SET amount = v_new_paid,
                    payment_method = v_payment_method,
                    payment_date = v_sale_date
                WHERE sale_id = p_sale_id;
            ELSE
                DELETE FROM public.customer_payments WHERE sale_id = p_sale_id;
            END IF;
        ELSE
            IF v_new_paid > v_total_paid THEN
                INSERT INTO public.customer_payments (
                    id, request_id, sale_id, payment_date, amount, payment_method, created_by
                ) VALUES (
                    gen_random_uuid(), gen_random_uuid(), p_sale_id, v_sale_date, v_new_paid - v_total_paid, v_payment_method, v_user_id
                );
            END IF;
        END IF;
    END IF;

    UPDATE public.sales
    SET sale_date = v_sale_date,
        customer_id = COALESCE((p_payload->>'contact_id')::uuid, v_sale.customer_id),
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
        'paid', v_new_paid,
        'outstanding', GREATEST(0, v_new_total - v_new_paid)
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
$function$;

CREATE OR REPLACE FUNCTION public.report_snapshot(p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare result jsonb; business_today date;
begin
 if not private.is_member() then raise exception 'Active membership required'; end if;
 select (now() at time zone timezone)::date into business_today from public.business_settings where id=true;
 if p_from is null or p_to is null or p_from>p_to or p_to>business_today or p_to-p_from>3660 then
 raise exception 'Choose a valid date range of at most 10 years ending today or earlier'; end if;
 with
 s as (select * from (select * from public.sales where deleted_at is null) sales where sale_date between p_from and p_to),
 costs as (
 select 'expense'::text source,e.id,e.expense_date date,e.description,e.amount,
   coalesce(r.treatment,'unreviewed') treatment,r.reason
 from (select * from public.expenses where deleted_at is null) e left join lateral(select treatment,reason from public.cost_reviews where expense_id=e.id order by id desc limit 1) r on true
 where e.expense_date between p_from and p_to
 union all
 select 'purchase',i.id,p.purchase_date,i.description,i.line_total,coalesce(r.treatment,'unreviewed'),r.reason
 from public.purchase_items i join (select * from public.purchases where deleted_at is null) p on p.id=i.purchase_id
 left join lateral(select treatment,reason from public.cost_reviews where purchase_item_id=i.id order by id desc limit 1) r on true
 where not i.affects_stock and p.purchase_date between p_from and p_to),
 customer_due as(select s.customer_id,c.name,sum(s.total-coalesce(pay.amount,0)) balance from (select * from public.sales where deleted_at is null) s join public.customers c on c.id=s.customer_id
 left join lateral(select sum(amount) amount from (select pay.* from public.customer_payments pay join public.sales parent on parent.id=pay.sale_id where parent.deleted_at is null) customer_payments where sale_id=s.id and payment_date<=p_to) pay on true
 where s.sale_date<=p_to group by s.customer_id,c.name having sum(s.total-coalesce(pay.amount,0))>0),
 supplier_due as(select p.supplier_id,c.name,sum(p.total-coalesce(pay.amount,0)) balance from (select * from public.purchases where deleted_at is null) p join public.suppliers c on c.id=p.supplier_id
 left join lateral(select sum(amount) amount from (select pay.* from public.supplier_payments pay join public.purchases parent on parent.id=pay.purchase_id where parent.deleted_at is null) supplier_payments where purchase_id=p.id and payment_date<=p_to) pay on true
 where p.purchase_date<=p_to group by p.supplier_id,c.name having sum(p.total-coalesce(pay.amount,0))>0),
 stock as(select p.id,p.name,p.code,p.size_label,p.unit,p.kind,p.minimum_stock,p.is_active,
 coalesce(m.balance_after,0) quantity,case when m.id is null then 0 else m.inventory_value_after end value
 from public.products p left join lateral(select * from public.stock_movements where product_id=p.id and movement_date<=p_to order by posting_number desc limit 1)m on true where p.is_stocked),
 item_alloc as(select i.*,s.discount,s.subtotal,
 row_number() over(partition by s.id order by i.id desc) last_item,
 round(case when s.subtotal>0 then s.discount*i.line_total/s.subtotal else 0 end,2) allocation
 from public.sale_items i join s on s.id=i.sale_id where i.deleted_at is null),
 item_net as(select *,line_total-case when last_item=1 then discount-sum(case when last_item<>1 then allocation else 0 end)over(partition by sale_id) else allocation end net from item_alloc),
 summary as(select
 coalesce((select sum(total) from s),0) revenue,
 coalesce((select sum(amount) from (select pay.* from public.customer_payments pay join public.sales parent on parent.id=pay.sale_id where parent.deleted_at is null) customer_payments where payment_date between p_from and p_to),0) collected,
 coalesce((select sum(total) from (select * from public.purchases where deleted_at is null) purchases where purchase_date between p_from and p_to),0) purchases,
 coalesce((select sum(amount) from (select pay.* from public.supplier_payments pay join public.purchases parent on parent.id=pay.purchase_id where parent.deleted_at is null) supplier_payments where payment_date between p_from and p_to),0) supplier_paid,
 coalesce((select sum(amount) from (select * from public.expenses where deleted_at is null) expenses where expense_date between p_from and p_to),0) expenses,
 coalesce((select sum(quantity*unit_cost) from item_net),0) known_cogs,
 (select count(*) from item_net where unit_cost is null) unknown_cost_items,
 (select count(*) from costs where treatment='unreviewed') unreviewed_costs,
 coalesce((select sum(amount) from costs where treatment='operating'),0) operating_costs,
 coalesce((select sum(balance) from customer_due),0) customer_due,
 coalesce((select sum(balance) from supplier_due),0) supplier_due,
 coalesce((select sum(quantity) from stock where kind='finished_brick'),0) bricks,
 (select count(*) from stock where is_active and quantity<=minimum_stock) low_stock,
 (select costing_confirmed from public.business_settings where id=true) costing_confirmed)
 select jsonb_build_object('from',p_from,'to',p_to,'summary',(select to_jsonb(x)||jsonb_build_object('estimated_profit',case when unknown_cost_items=0 and unreviewed_costs=0 and costing_confirmed then revenue-known_cogs-operating_costs end)from summary x),
 'daily',coalesce((select jsonb_agg(to_jsonb(x) order by x.date) from(select d::date date,coalesce((select sum(total) from s where sale_date=d::date),0) revenue,coalesce((select sum(amount) from (select pay.* from public.customer_payments pay join public.sales parent on parent.id=pay.sale_id where parent.deleted_at is null) customer_payments where payment_date=d::date),0) collected from generate_series(p_from::timestamp,p_to::timestamp,interval '1 day')d)x),'[]'),
 'products',coalesce((select jsonb_agg(to_jsonb(x) order by x.code)from(select product_id,product_code code,product_name name,size_label,sum(quantity) quantity,sum(net) revenue from item_net group by product_id,product_code,product_name,size_label)x),'[]'),
 'purchases',coalesce((select jsonb_agg(to_jsonb(x) order by x.name)from(select supplier_id,supplier_name name,count(*) transactions,sum(total) amount from (select * from public.purchases where deleted_at is null) purchases where purchase_date between p_from and p_to group by supplier_id,supplier_name)x),'[]'),
 'production',coalesce((select jsonb_agg(to_jsonb(x) order by x.code)from(select p.code,p.name,sum(e.quantity_produced) produced,sum(e.rejected_quantity) rejected,sum(e.net_quantity) net from public.production_totals_source e join public.products p on p.id=e.product_id where production_date between p_from and p_to group by p.id)x),'[]'),
 'expenses',coalesce((select jsonb_agg(to_jsonb(x) order by x.category)from(select c.name category,sum(e.amount) amount from (select * from public.expenses where deleted_at is null) e join public.expense_categories c on c.id=e.category_id where expense_date between p_from and p_to group by c.id)x),'[]'),
 'stock',coalesce((select jsonb_agg(to_jsonb(stock)order by code)from stock),'[]'),
 'customers',coalesce((select jsonb_agg(to_jsonb(customer_due)order by name)from customer_due),'[]'),
 'suppliers',coalesce((select jsonb_agg(to_jsonb(supplier_due)order by name)from supplier_due),'[]'),
 'costs',coalesce((select jsonb_agg(to_jsonb(costs)order by date,id)from costs),'[]'),
 'recent_sales',coalesce((select jsonb_agg(to_jsonb(x))from(select id,sale_date date,customer_name name,total from (select * from public.sales where deleted_at is null) sales where sale_date<=p_to order by sale_date desc,created_at desc,id limit 5)x),'[]'),
 'recent_purchases',coalesce((select jsonb_agg(to_jsonb(x))from(select id,purchase_date date,supplier_name name,total from (select * from public.purchases where deleted_at is null) purchases where purchase_date<=p_to order by purchase_date desc,created_at desc,id limit 5)x),'[]')
 ) into result;
 return result;
end $function$;

CREATE OR REPLACE VIEW public.v_reconciliation_sale_items AS
SELECT si.id AS sale_item_id,
    s.id AS sale_id,
    s.receipt_number,
    s.sale_date,
    p.id AS product_id,
    p.code AS product_code,
    p.name AS product_name,
    si.quantity AS sale_item_quantity,
    COALESCE(sum(- sm.quantity_change), 0::numeric) AS net_stock_deducted,
    si.quantity::numeric - COALESCE(sum(- sm.quantity_change), 0::numeric) AS discrepancy
FROM public.sale_items si
JOIN public.sales s ON s.id = si.sale_id AND s.deleted_at IS NULL
JOIN public.products p ON p.id = si.product_id
LEFT JOIN public.stock_movements sm ON sm.sale_item_id = si.id OR sm.edit_of_sale_item_id = si.id
WHERE si.deleted_at IS NULL
GROUP BY si.id, s.id, s.receipt_number, s.sale_date, p.id, p.code, p.name, si.quantity
HAVING si.quantity::numeric <> COALESCE(sum(- sm.quantity_change), 0::numeric);

CREATE OR REPLACE VIEW public.v_reconciliation_product_balances AS
WITH latest_movements AS (
    SELECT DISTINCT ON (stock_movements.product_id) stock_movements.product_id,
        stock_movements.balance_after AS ledger_balance,
        stock_movements.posting_number
    FROM public.stock_movements
    ORDER BY stock_movements.product_id, stock_movements.posting_number DESC
), active_sales AS (
    SELECT si.product_id,
        COALESCE(sum(si.quantity::numeric), 0::numeric) AS total_sold_active
    FROM public.sale_items si
    JOIN public.sales s ON s.id = si.sale_id AND s.deleted_at IS NULL
    WHERE si.deleted_at IS NULL
    GROUP BY si.product_id
), production_movements AS (
    SELECT sm.product_id,
        COALESCE(sum(CASE WHEN sm.quantity_change > 0::numeric THEN sm.quantity_change ELSE 0::numeric END), 0::numeric) AS total_produced,
        COALESCE(sum(CASE WHEN sm.quantity_change < 0::numeric AND sm.reversal_of IS NOT NULL THEN sm.quantity_change ELSE 0::numeric END), 0::numeric) AS production_reversals
    FROM public.stock_movements sm
    WHERE sm.production_session_id IS NOT NULL OR sm.reason ~~* 'Production%'::text
    GROUP BY sm.product_id
), purchase_items_active AS (
    SELECT pi.product_id,
        COALESCE(sum(pi.quantity::numeric), 0::numeric) AS total_purchased
    FROM public.purchase_items pi
    JOIN public.purchases pu ON pu.id = pi.purchase_id AND pu.deleted_at IS NULL
    GROUP BY pi.product_id
), raw_material_consumption AS (
    SELECT sm.product_id,
        COALESCE(sum(sm.quantity_change), 0::numeric) AS total_consumed
    FROM public.stock_movements sm
    WHERE sm.quantity_change < 0::numeric AND (sm.production_session_id IS NOT NULL OR sm.reason ~~* '%production%'::text OR sm.reason ~~* '%consumed%'::text)
    GROUP BY sm.product_id
), other_adjustments AS (
    SELECT sm.product_id,
        COALESCE(sum(sm.quantity_change), 0::numeric) AS other_adjustments
    FROM public.stock_movements sm
    WHERE sm.movement_type = 'adjustment'::text
      AND sm.production_session_id IS NULL
      AND (sm.reason IS NULL OR (sm.reason !~~* 'Production%'::text AND sm.reason !~~* '%Delete sales%'::text))
      AND sm.edit_of_sale_item_id IS NULL
      AND sm.reversal_of IS NULL
    GROUP BY sm.product_id
)
SELECT p.id AS product_id,
    p.code AS product_code,
    p.name AS product_name,
    p.kind,
    COALESCE(lm.ledger_balance, 0::numeric) AS ledger_balance,
    CASE
        WHEN p.kind = 'finished_brick'::text THEN COALESCE(prod.total_produced + prod.production_reversals, 0::numeric) - COALESCE(sa.total_sold_active, 0::numeric) + COALESCE(adj.other_adjustments, 0::numeric)
        ELSE COALESCE(pur.total_purchased, 0::numeric) + COALESCE(rmc.total_consumed, 0::numeric) + COALESCE(adj.other_adjustments, 0::numeric)
    END AS expected_balance,
    COALESCE(lm.ledger_balance, 0::numeric) -
    CASE
        WHEN p.kind = 'finished_brick'::text THEN COALESCE(prod.total_produced + prod.production_reversals, 0::numeric) - COALESCE(sa.total_sold_active, 0::numeric) + COALESCE(adj.other_adjustments, 0::numeric)
        ELSE COALESCE(pur.total_purchased, 0::numeric) + COALESCE(rmc.total_consumed, 0::numeric) + COALESCE(adj.other_adjustments, 0::numeric)
    END AS discrepancy
FROM public.products p
LEFT JOIN latest_movements lm ON lm.product_id = p.id
LEFT JOIN active_sales sa ON sa.product_id = p.id
LEFT JOIN production_movements prod ON prod.product_id = p.id
LEFT JOIN purchase_items_active pur ON pur.product_id = p.id
LEFT JOIN raw_material_consumption rmc ON rmc.product_id = p.id
LEFT JOIN other_adjustments adj ON adj.product_id = p.id
WHERE COALESCE(lm.ledger_balance, 0::numeric) <>
    CASE
        WHEN p.kind = 'finished_brick'::text THEN COALESCE(prod.total_produced + prod.production_reversals, 0::numeric) - COALESCE(sa.total_sold_active, 0::numeric) + COALESCE(adj.other_adjustments, 0::numeric)
        ELSE COALESCE(pur.total_purchased, 0::numeric) + COALESCE(rmc.total_consumed, 0::numeric) + COALESCE(adj.other_adjustments, 0::numeric)
    END;
