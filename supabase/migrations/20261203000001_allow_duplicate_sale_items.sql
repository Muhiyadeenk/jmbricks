-- ============================================================================
-- Allow multiple line items of the same product_id within one sales bill,
-- add nullable delivery_location on sale_items, and update execute_operation_legacy
-- and edit_sale to match sale_items by id with accurate per-line stock tracking.
-- ============================================================================

ALTER TABLE public.sale_items
DROP CONSTRAINT IF EXISTS sale_items_sale_id_product_id_key;

CREATE INDEX IF NOT EXISTS sale_items_sale_id_idx ON public.sale_items (sale_id);

ALTER TABLE public.sale_items
ADD COLUMN IF NOT EXISTS delivery_location text;

CREATE OR REPLACE FUNCTION public.execute_operation_legacy(p_kind text, p_request_id uuid, p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_variable
declare
 actor uuid:=auth.uid(); member public.profiles; settings public.business_settings; prior public.operation_requests;
 id uuid; row_id uuid; contact uuid; product public.products; old_product public.products;
 item jsonb; day date; qty numeric; price numeric; amount numeric; rejected numeric; net numeric;
 subtotal numeric:=0; discount numeric:=0; paid numeric:=0; total numeric; cost numeric; old_total numeric;
 method text; result jsonb; customer_name text; customer_phone text; seen uuid[]:='{}'; is_owner boolean;
 product_kind text; product_unit text; stocked boolean; updated timestamptz; transaction_day date;
begin
 if actor is null then raise exception 'Sign in before recording entries' using errcode='42501'; end if;
 if p_request_id is null or jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text)>500000 then raise exception 'Invalid request'; end if;
 update public.business_settings set write_version=write_version+1 where business_settings.id=true returning * into settings;
 if not found then raise exception 'Business settings are missing'; end if;
 select * into member from public.profiles where profiles.id=actor for share;
 if not found or not member.is_active or member.role not in ('owner','staff') then raise exception 'Your account cannot record entries' using errcode='42501'; end if;
 is_owner:=member.role='owner';
 select * into prior from public.operation_requests where operation_requests.id=p_request_id;
 if found then
  if prior.actor_id<>actor or prior.kind<>p_kind or prior.payload<>p_payload then raise exception 'Request ID already belongs to a different operation'; end if;
  return prior.result;
 end if;
 if p_payload ? 'currency' and p_payload->>'currency' is distinct from settings.currency then raise exception 'Business currency changed. Reload before saving'; end if;
 if p_kind not in ('product','category','sale','purchase','production','expense','adjustment','customer_payment','supplier_payment') then raise exception 'Unknown operation'; end if;
 if p_kind in ('product','category','adjustment') and not is_owner then raise exception 'Only the owner can perform this operation' using errcode='42501'; end if;
 if length(coalesce(p_payload->>'notes',''))>4000 then raise exception 'Notes must be under 4,000 characters'; end if;

 if p_kind='product' then
  id:=coalesce(nullif(p_payload->>'id','')::uuid,gen_random_uuid());
  select * into old_product from public.products where products.id=id;
  if found and (nullif(p_payload->>'updated_at','')::timestamptz is distinct from old_product.updated_at) then raise exception 'Product changed. Reload it before editing'; end if;
  product_kind:=p_payload->>'kind';product_unit:=p_payload->>'unit';stocked:=coalesce((p_payload->>'is_stocked')::boolean,false);
  if product_kind not in ('finished_brick','raw_material') or product_kind is null then raise exception 'Choose a product type'; end if;
  if old_product.id is not null and (exists(select 1 from public.stock_movements where product_id=id) or exists(select 1 from public.sale_items where product_id=id) or exists(select 1 from public.purchase_items where product_id=id) or exists(select 1 from public.production_entries where product_id=id)) then
   if product_kind<>old_product.kind or product_unit<>old_product.unit or stocked<>old_product.is_stocked or
      (p_payload->>'length_mm')::numeric is distinct from old_product.length_mm or
      (p_payload->>'width_mm')::numeric is distinct from old_product.width_mm or
      (p_payload->>'height_mm')::numeric is distinct from old_product.height_mm or trim(p_payload->>'code')<>old_product.code then
    raise exception 'Code, dimensions, unit and inventory type cannot change after use. Create a distinct product instead';
   end if;
  end if;
  insert into public.products(id,name,code,kind,unit,is_stocked,length_mm,width_mm,height_mm,size_label,selling_price,production_cost,minimum_stock,is_active)
  values(id,trim(p_payload->>'name'),trim(p_payload->>'code'),product_kind,product_unit,stocked,
   case when p_payload->>'length_mm' is not null then private.number_input(p_payload->>'length_mm','Length',0.01,2) end,
   case when p_payload->>'width_mm' is not null then private.number_input(p_payload->>'width_mm','Width',0.01,2) end,
   case when p_payload->>'height_mm' is not null then private.number_input(p_payload->>'height_mm','Height',0.01,2) end,
   nullif(trim(p_payload->>'size_label'),''),private.number_input(p_payload->>'selling_price','Selling price'),
   case when p_payload->>'production_cost' is not null then private.number_input(p_payload->>'production_cost','Production cost') end,
   private.number_input(p_payload->>'minimum_stock','Minimum stock',0,case when product_unit in ('brick','piece','bag') then 0 else 3 end),
   coalesce((p_payload->>'is_active')::boolean,true))
  on conflict on constraint products_pkey do update set name=excluded.name,code=excluded.code,kind=excluded.kind,unit=excluded.unit,is_stocked=excluded.is_stocked,
   length_mm=excluded.length_mm,width_mm=excluded.width_mm,height_mm=excluded.height_mm,size_label=excluded.size_label,selling_price=excluded.selling_price,
   production_cost=excluded.production_cost,minimum_stock=excluded.minimum_stock,is_active=excluded.is_active returning products.updated_at into updated;
  result:=jsonb_build_object('id',id,'updated_at',updated);
 elsif p_kind='category' then
  insert into public.expense_categories(name) values(trim(p_payload->>'name')) returning expense_categories.id into id;
  result:=jsonb_build_object('id',id);
 else
  day:=private.operation_date(p_payload->>'date',settings.timezone);
  if p_kind in ('sale','purchase','production','adjustment') and not settings.costing_confirmed then raise exception 'Owner must confirm the inventory costing method in Settings first'; end if;
  if p_kind in ('sale','purchase') then
   if jsonb_typeof(p_payload->'items') is distinct from 'array' or jsonb_array_length(p_payload->'items')<1 then raise exception 'Add at least 1 item'; end if;
   if p_kind='purchase' and jsonb_array_length(p_payload->'items')>100 then raise exception 'Add between 1 and 100 items'; end if;
   contact:=private.contact_id(p_kind,p_payload);
   method:=private.payment_method(p_payload->>'payment_method');
   paid:=private.number_input(p_payload->>'paid','Amount paid');
   discount:=case when p_kind='sale' then private.number_input(coalesce(p_payload->>'discount','0'),'Discount') else 0 end;
   -- Validate every item first. Ignore frontend totals and stock flags.
   for item in select value from jsonb_array_elements(p_payload->'items') loop
    select * into product from public.products where products.id=(item->>'product_id')::uuid and is_active;
    if not found then raise exception 'Choose an active product for every line'; end if;
    if p_kind='purchase' then
     if product.id=any(seen) then raise exception 'Combine duplicate product lines'; end if;
     seen:=array_append(seen,product.id);
    end if;
    if p_kind='sale' and product.kind<>'finished_brick' then raise exception 'Only finished bricks can be sold here'; end if;
    qty:=private.number_input(item->>'quantity','Quantity',0.001,case when product.unit in ('brick','piece','bag') then 0 else 3 end);
    price:=private.number_input(item->>'price','Unit price');
    subtotal:=subtotal+round(qty*price,2);
   end loop;
   total:=subtotal-discount;
   if discount>subtotal or paid>total then raise exception 'Discount or payment exceeds the transaction total'; end if;
   if p_kind='sale' then
    select name,phone into customer_name,customer_phone from public.customers where customers.id=contact;
    insert into public.sales(request_id,sale_date,customer_id,subtotal,discount,currency,notes,created_by,customer_name,customer_phone)
    values(p_request_id,day,contact,subtotal,discount,settings.currency,p_payload->>'notes',actor,customer_name,customer_phone) returning sales.id into id;
   else
    select name,phone into customer_name,customer_phone from public.suppliers where suppliers.id=contact;
    insert into public.purchases(request_id,purchase_date,supplier_id,total,currency,notes,created_by,supplier_name,supplier_phone)
    values(p_request_id,day,contact,total,settings.currency,p_payload->>'notes',actor,customer_name,customer_phone) returning purchases.id into id;
   end if;
   for item in select value from jsonb_array_elements(p_payload->'items') loop
    select * into product from public.products where products.id=(item->>'product_id')::uuid;
    qty:=(item->>'quantity')::numeric;price:=(item->>'price')::numeric;
    if p_kind='sale' then
     insert into public.sale_items(sale_id,product_id,product_name,product_code,size_label,quantity,unit_price,cost_method,delivery_date,delivery_location)
     values(id,product.id,product.name,product.code,product.size_label,qty,price,settings.inventory_costing_method,nullif(trim(item->>'delivery_date'),'')::date,nullif(trim(item->>'delivery_location'),'')) returning sale_items.id into row_id;
     cost:=private.move_stock(product.id,-qty,day,'sale',row_id,actor);
     update public.sale_items set unit_cost=cost where sale_items.id=row_id;
    else
     insert into public.purchase_items(purchase_id,product_id,description,item_type,unit,affects_stock,quantity,unit_cost,product_code)
     values(id,product.id,product.name,product.kind,product.unit,product.is_stocked,qty,price,product.code) returning purchase_items.id into row_id;
     if product.is_stocked then perform private.move_stock(product.id,qty,day,'purchase',row_id,actor,round(qty*price,2)/qty); end if;
    end if;
   end loop;
   if paid>0 then
    if p_kind='sale' then insert into public.customer_payments(request_id,sale_id,payment_date,amount,payment_method,created_by) values(gen_random_uuid(),id,day,paid,method,actor);
    else insert into public.supplier_payments(request_id,purchase_id,payment_date,amount,payment_method,created_by) values(gen_random_uuid(),id,day,paid,method,actor); end if;
   end if;
   result:=jsonb_build_object('id',id,'total',total,'paid',paid,'outstanding',total-paid);
  elsif p_kind='production' then
   select * into product from public.products where products.id=(p_payload->>'product_id')::uuid and is_active and kind='finished_brick';
   if not found then raise exception 'Choose an active finished brick'; end if;
   qty:=private.number_input(p_payload->>'quantity','Quantity produced',1,0);
   rejected:=private.number_input(p_payload->>'rejected','Rejected quantity',0,0);
   if rejected>qty then raise exception 'Rejected quantity cannot exceed production'; end if;
   net:=qty-rejected;cost:=product.production_cost;
   insert into public.production_entries(request_id,production_date,product_id,quantity_produced,rejected_quantity,unit_cost,notes,created_by)
   values(p_request_id,day,product.id,qty,rejected,cost,p_payload->>'notes',actor) returning production_entries.id into id;
   if net>0 then perform private.move_stock(product.id,net,day,'production',id,actor,cost); end if;
   result:=jsonb_build_object('id',id,'net_quantity',net);
  elsif p_kind='adjustment' then
   select * into product from public.products where products.id=(p_payload->>'product_id')::uuid and is_stocked;
   if not found then raise exception 'Choose a stocked product'; end if;
   qty:=private.number_input(p_payload->>'quantity','Adjustment quantity',0.001,case when product.unit in ('brick','piece','bag') then 0 else 3 end);
   if p_payload->>'direction' not in ('add','remove') or p_payload->>'direction' is null then raise exception 'Choose add or remove'; end if;
   if p_payload->>'reason' is null or length(trim(p_payload->>'reason')) not between 5 and 1000 then raise exception 'Provide an adjustment reason (5–1000 characters)'; end if;
   if p_payload->>'direction'='remove' then qty:=-qty;
   elsif p_payload->>'cost' is not null then cost:=private.number_input(p_payload->>'cost','Unit cost'); end if;
   perform private.move_stock(product.id,qty,day,'adjustment',null,actor,cost,p_payload->>'reason');
   select stock_movements.id into id from public.stock_movements where product_id=product.id order by posting_number desc limit 1;
   result:=jsonb_build_object('id',id);
  elsif p_kind='expense' then
   if not exists(select 1 from public.expense_categories where expense_categories.id=(p_payload->>'category_id')::uuid and is_active) then raise exception 'Choose an active expense category'; end if;
   amount:=private.number_input(p_payload->>'amount','Expense amount',0.01);
   method:=private.payment_method(p_payload->>'payment_method');
   insert into public.expenses(request_id,expense_date,category_id,description,amount,currency,payment_method,notes,created_by)
   values(p_request_id,day,(p_payload->>'category_id')::uuid,trim(p_payload->>'description'),amount,settings.currency,method,p_payload->>'notes',actor) returning expenses.id into id;
   result:=jsonb_build_object('id',id,'total',amount);
  elsif p_kind in ('customer_payment','supplier_payment') then
   id:=(p_payload->>'transaction_id')::uuid;
   amount:=private.number_input(p_payload->>'amount','Payment amount',0.01);
   method:=private.payment_method(p_payload->>'payment_method');
   if p_kind='customer_payment' then
    select s.total,s.sale_date into old_total,transaction_day from public.sales s where s.id=id;
    if not found then raise exception 'Sale not found'; end if;
    if day<transaction_day then raise exception 'Payment date cannot precede the sale'; end if;
    select coalesce(sum(customer_payments.amount),0) into paid from public.customer_payments where sale_id=id;
    if amount>old_total-paid then raise exception 'Payment exceeds the outstanding balance'; end if;
    insert into public.customer_payments(request_id,sale_id,payment_date,amount,payment_method,notes,created_by)
    values(p_request_id,id,day,amount,method,p_payload->>'notes',actor) returning customer_payments.id into row_id;
   else
    select p.total,p.purchase_date into old_total,transaction_day from public.purchases p where p.id=id;
    if not found then raise exception 'Purchase not found'; end if;
    if day<transaction_day then raise exception 'Payment date cannot precede the purchase'; end if;
    select coalesce(sum(supplier_payments.amount),0) into paid from public.supplier_payments where purchase_id=id;
    if amount>old_total-paid then raise exception 'Payment exceeds the outstanding balance'; end if;
    insert into public.supplier_payments(request_id,purchase_id,payment_date,amount,payment_method,notes,created_by)
    values(p_request_id,id,day,amount,method,p_payload->>'notes',actor) returning supplier_payments.id into row_id;
   end if;
   result:=jsonb_build_object('id',row_id,'transaction_id',id,'outstanding',old_total-paid-amount);
  end if;
 end if;
 insert into public.operation_requests(id,actor_id,kind,payload,result) values(p_request_id,actor,p_kind,p_payload,result);
 return result;
end $function$;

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
    v_prod RECORD;
    v_prod_id uuid;
    v_prod_qty numeric;
    v_prod_price numeric;
    v_prod_delivery_date date;
    v_prod_delivery_location text;
    v_delta numeric;
    v_curr_balance numeric;
    v_new_balance numeric;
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

    v_new_discount := COALESCE((p_payload->>'discount')::numeric, 0);
    IF v_new_discount < 0 THEN
        RAISE EXCEPTION 'Discount cannot be negative';
    END IF;

    -- Validate all payload items (duplicates of product_id are allowed)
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

        v_new_subtotal := v_new_subtotal + (v_item.quantity * v_item.price);
    END LOOP;

    v_new_total := v_new_subtotal - v_new_discount;
    IF v_new_total < 0 THEN
        RAISE EXCEPTION 'Discount (% %) exceeds subtotal (% %)', v_new_discount, v_sale.currency, v_new_subtotal, v_sale.currency;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_total_paid
    FROM public.customer_payments
    WHERE sale_id = p_sale_id;

    IF v_new_total < v_total_paid THEN
        RAISE EXCEPTION 'Sale total (% %) cannot be less than payments already received (% %)',
            v_new_total, v_sale.currency, v_total_paid, v_sale.currency;
    END IF;

    -- A) Process existing sale_items matched by id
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
                line_total = v_prod_qty * v_prod_price,
                delivery_date = v_prod_delivery_date,
                delivery_location = v_prod_delivery_location
            WHERE id = v_orig_item.id;

        ELSE
            -- Line removed OR product_id changed (old line restored; changed product inserted as new line in step B)
            IF v_orig_item.quantity > 0 THEN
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
            END IF;

            IF EXISTS (
                SELECT 1 FROM public.stock_movements
                WHERE sale_item_id = v_orig_item.id OR edit_of_sale_item_id = v_orig_item.id
            ) THEN
                UPDATE public.sale_items
                SET quantity = 0, unit_price = 0, line_total = 0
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
            quantity, unit_price, line_total, cost_method, delivery_date, delivery_location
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
            'moving_weighted_average',
            v_item.delivery_date,
            v_item.delivery_location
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
$function$;
