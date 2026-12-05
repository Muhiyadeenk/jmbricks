-- ============================================================================
-- Fix edit_sale RPC error: `column "line_total" can only be updated to DEFAULT`
-- (sale_items.line_total is GENERATED ALWAYS AS (round(quantity * unit_price, 2)) STORED).
-- Also support payment updates when `paid` is supplied in edit_sale payload,
-- preserve inventory_value_after / unit_cost on sale edits, and make
-- private.delete_transaction reverse net stock across edited sale_items.
-- ============================================================================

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

    -- Validate every payload item (duplicate product_id lines are intentionally allowed)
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

    -- Validate payment state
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

    -- A) Process existing sale_items matched strictly by sale_items.id
    FOR v_orig_item IN
        SELECT si.*, p.code AS product_code, p.name AS product_name
        FROM public.sale_items si
        JOIN public.products p ON p.id = si.product_id
        WHERE si.sale_id = p_sale_id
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

            -- Do NOT assign line_total; Postgres computes it automatically
            UPDATE public.sale_items
            SET quantity = v_prod_qty,
                unit_price = v_prod_price,
                delivery_date = v_prod_delivery_date,
                delivery_location = v_prod_delivery_location
            WHERE id = v_orig_item.id;

        ELSE
            -- Line removed OR brick size changed (restore old line; changed product inserted in step B)
            IF v_orig_item.quantity > 0 THEN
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
            END IF;

            IF EXISTS (
                SELECT 1 FROM public.stock_movements
                WHERE sale_item_id = v_orig_item.id OR edit_of_sale_item_id = v_orig_item.id
            ) THEN
                -- Do NOT assign line_total; Postgres computes 0 automatically
                UPDATE public.sale_items
                SET quantity = 0, unit_price = 0
                WHERE id = v_orig_item.id;
            ELSE
                DELETE FROM public.sale_items WHERE id = v_orig_item.id;
            END IF;
        END IF;
    END LOOP;

    -- B) Newly added lines (no matching kept sale_item id)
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

        -- Do NOT include line_total; Postgres computes it automatically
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

    -- Update customer_payments if paid was explicitly passed in payload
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

    -- Update sales header (total is GENERATED ALWAYS AS (subtotal - discount))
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

CREATE OR REPLACE FUNCTION private.delete_transaction(p_kind text, p_request_id uuid, p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
 actor uuid:=auth.uid(); prior public.operation_requests; target uuid; why text; tab text; old jsonb; result jsonb;
 m record; latest public.stock_movements; previous public.stock_movements; day date; new_qty numeric; new_value numeric; now_time timestamptz:=now();
begin
 if actor is null or not private.is_owner() then raise exception 'Only the active owner can delete entries' using errcode='42501'; end if;
 if p_request_id is null or jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text)>100000 then raise exception 'Invalid delete request'; end if;
 select * into prior from public.operation_requests where id=p_request_id;
 if found then
  if prior.actor_id<>actor or prior.kind<>p_kind or prior.payload<>p_payload then raise exception 'Request ID already belongs to a different operation'; end if;
  return prior.result;
 end if;
 tab:=case p_kind when 'delete_sale' then 'sales' when 'delete_purchase' then 'purchases' when 'delete_expense' then 'expenses' end;
 if tab is null then raise exception 'Invalid delete type'; end if;
 target:=(p_payload->>'transaction_id')::uuid; why:=trim(p_payload->>'reason');
 if why is null or length(why) not between 5 and 1000 then raise exception 'Enter a deletion reason (5–1000 characters)'; end if;
 execute format('select to_jsonb(t) from public.%I t where id=$1 for update',tab) into old using target;
 if old is null then raise exception 'Entry not found'; end if;
 if old->>'deleted_at' is null then
  select (now() at time zone timezone)::date into day from public.business_settings where id=true;
  if p_kind='delete_sale' then
   -- Reverse net stock deducted across all sale_items (including edited lines)
   for m in
    select
     sm.product_id,
     sum(sm.quantity_change) as quantity_change,
     max(sm.unit_cost) as unit_cost,
     (array_agg(sm.id order by sm.posting_number desc))[1] as latest_movement_id
    from public.stock_movements sm
    where sm.sale_item_id in (select id from public.sale_items where sale_id=target)
       or sm.edit_of_sale_item_id in (select id from public.sale_items where sale_id=target)
    group by sm.product_id
    having sum(sm.quantity_change)<>0
    order by sm.product_id
   loop
    select * into latest from public.stock_movements where product_id=m.product_id order by posting_number desc limit 1;
    if day<latest.movement_date then raise exception 'Cannot reverse stock before its latest movement date'; end if;
    new_qty:=latest.balance_after-m.quantity_change;
    if new_qty<0 then raise exception 'Cannot reverse sale stock: resulting stock would be negative'; end if;
    new_value:=case
     when latest.inventory_value_after is null or m.unit_cost is null then null
     when latest.balance_after=0 then -m.quantity_change*m.unit_cost
     else latest.inventory_value_after-m.quantity_change*m.unit_cost
    end;
    if new_qty=0 then new_value:=0; end if;
    insert into public.stock_movements(request_id,product_id,movement_date,movement_type,quantity_change,unit_cost,reason,created_by,balance_after,inventory_value_after,reversal_of)
    values(gen_random_uuid(),m.product_id,day,'adjustment',-m.quantity_change,m.unit_cost,'Delete '||tab||' '||target||': '||why,actor,new_qty,new_value,m.latest_movement_id);
   end loop;
  elsif p_kind='delete_purchase' then
   for m in select sm.* from public.stock_movements sm
    where sm.purchase_item_id in (select id from public.purchase_items where purchase_id=target)
    order by sm.product_id
   loop
    select * into latest from public.stock_movements where product_id=m.product_id order by posting_number desc limit 1;
    if day<latest.movement_date then raise exception 'Cannot reverse stock before its latest movement date'; end if;
    new_qty:=latest.balance_after-m.quantity_change;
    if new_qty<0 then raise exception 'Cannot delete purchase: its stock has already been used'; end if;
    if latest.id<>m.id then raise exception 'Cannot delete purchase: this product has later stock movements. An owner stock/cost correction is required.'; end if;
    select * into previous from public.stock_movements where product_id=m.product_id and posting_number<m.posting_number order by posting_number desc limit 1;
    new_value:=case when found then previous.inventory_value_after else 0 end;
    if new_qty=0 then new_value:=0; end if;
    insert into public.stock_movements(request_id,product_id,movement_date,movement_type,quantity_change,unit_cost,reason,created_by,balance_after,inventory_value_after,reversal_of)
    values(gen_random_uuid(),m.product_id,day,'adjustment',-m.quantity_change,m.unit_cost,'Delete '||tab||' '||target||': '||why,actor,new_qty,new_value,m.id);
   end loop;
  end if;
  execute format('update public.%I set deleted_at=$1,deleted_by=$2,deletion_reason=$3 where id=$4',tab) using now_time,actor,why,target;
 end if;
 result:=jsonb_build_object('id',target,'deleted',true);
 insert into public.operation_requests(id,actor_id,kind,payload,result) values(p_request_id,actor,p_kind,p_payload,result);
 return result;
end $function$;
