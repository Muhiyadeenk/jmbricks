import { supabase } from '../lib/supabase.js';
import { calculateAvailableStock, calculateRawMaterialStock } from './calculations.js';
export const formats = {
  sales: { table: 'sales_history', date: 'sale_date', search: 'customer_name', operation: 'sale', title: 'Sales' },
  purchases: { table: 'purchases_history', date: 'purchase_date', search: 'supplier_name', operation: 'purchase', title: 'Purchases' },
  production: { table: 'production_history', date: 'production_date', search: 'product_name', operation: 'production', title: 'Production' },
  expenses: { table: 'expenses_history', date: 'expense_date', search: 'description', operation: 'expense', title: 'Expenses' },
};
export function today(timezone) {
  const parts=new Intl.DateTimeFormat('en-GB',{timeZone:timezone,year:'numeric',month:'2-digit',day:'2-digit'}).formatToParts(new Date());
  const get=k=>parts.find(p=>p.type===k).value;
  return `${get('year')}-${get('month')}-${get('day')}`;
}
export const currency = (value, code='INR') => new Intl.NumberFormat('en-IN',{style:'currency',currency:code,minimumFractionDigits:2,maximumFractionDigits:2}).format(Number(value||0));
export async function allRows(table, configure=q=>q) {
  const rows=[];
  for(let offset=0;;offset+=500){
    const {data,error}=await configure(supabase.from(table).select('*')).order('id').range(offset,offset+499);
    if(error) throw error;
    rows.push(...data);
    if(data.length<500) return rows;
  }
}
export async function catalog() {
  const [
    products,
    customers,
    suppliers,
    categories,
    activePurchases,
    purchaseItems,
    stockMovements,
    activeSales,
    saleItems
  ] = await Promise.all([
    allRows('production_inventory').then(rows=>rows.map(p=>({
      ...p,
      brick_size: p.production_brick_size,
      default_quantity: p.production_default_quantity,
    }))),
    allRows('customers',q=>q.eq('is_active',true)),
    allRows('suppliers',q=>q.eq('is_active',true)),
    allRows('expense_categories',q=>q.eq('is_active',true)),
    allRows('purchases', q => q.is('deleted_at', null)).catch(() => []),
    allRows('purchase_items').catch(() => []),
    allRows('stock_movements').catch(() => []),
    allRows('sales', q => q.is('deleted_at', null)).catch(() => []),
    allRows('sale_items').catch(() => []),
  ]);

  // Calculate Total Purchased directly from active database purchase records (strictly excluding deleted purchases)
  const activePurchaseIds = new Set((activePurchases || []).map(p => p.id));
  const activeItems = (purchaseItems || []).filter(item => activePurchaseIds.has(item.purchase_id));

  const purchasedByProduct = {};
  activeItems.forEach(item => {
    purchasedByProduct[item.product_id] = (purchasedByProduct[item.product_id] || 0) + Number(item.quantity || 0);
  });

  // Calculate Total Sold directly from active database sale records (strictly excluding deleted sales)
  const activeSaleIds = new Set((activeSales || []).map(s => s.id));
  const activeSoldItems = (saleItems || []).filter(item => activeSaleIds.has(item.sale_id));

  const soldByProduct = {};
  activeSoldItems.forEach(item => {
    soldByProduct[item.product_id] = (soldByProduct[item.product_id] || 0) + Number(item.quantity || 0);
  });

  // Calculate production consumption and valid adjustments from stock movements
  const consumedByProduct = {};
  const adjustmentsByProduct = {};

  (stockMovements || []).forEach(m => {
    // Exclude stock reversal movements from deleted purchases (e.g. 'Delete purchases ...')
    if (m.reason && m.reason.startsWith('Delete purchases')) return;
    if (m.movement_type === 'purchase') return; // Handled directly from active purchase_items above

    if (m.quantity_change < 0 && (m.production_session_id || m.reason?.toLowerCase().includes('production') || m.reason?.toLowerCase().includes('consumed'))) {
      consumedByProduct[m.product_id] = (consumedByProduct[m.product_id] || 0) + Math.abs(Number(m.quantity_change || 0));
    } else {
      adjustmentsByProduct[m.product_id] = (adjustmentsByProduct[m.product_id] || 0) + Number(m.quantity_change || 0);
    }
  });

  // Apply accurate Total Produced, Sold, and Available Stock to finished bricks and raw materials
  products.forEach(p => {
    if (p.kind === 'finished_brick') {
      const sold = soldByProduct[p.id] != null ? soldByProduct[p.id] : Number(p.total_sold || 0);
      const produced = Number(p.total_produced || 0);
      const rejected = Number(p.total_rejected || 0);
      const otherAdj = Number(p.other_stock_change || 0);

      p.total_sold = sold;
      // Formula: Available Stock = Total Production − Total Sold − Rejected Bricks + Other Receipts/Adjustments
      p.available_quantity = calculateAvailableStock({
        totalProduced: produced,
        totalSold: sold,
        totalRejected: rejected,
        otherAdjustments: otherAdj
      });
    } else if (p.kind === 'raw_material') {
      const purchased = purchasedByProduct[p.id] || 0;
      const consumed = consumedByProduct[p.id] || 0;
      const adjustments = adjustmentsByProduct[p.id] || 0;

      p.total_purchased = purchased;
      p.total_consumed = consumed;
      // Formula: Available Stock = Total Purchased − Consumed in Production + Other Valid Stock Adjustments
      p.available_quantity = calculateRawMaterialStock({
        totalPurchased: purchased,
        totalConsumed: consumed,
        otherAdjustments: adjustments
      });
    }
  });
  customers.sort((a,b)=>{
    if(a.created_at && b.created_at){
      const diff=new Date(b.created_at)-new Date(a.created_at);
      if(!isNaN(diff)&&diff!==0) return diff;
    }
    if(a.created_at && !b.created_at) return -1;
    if(!a.created_at && b.created_at) return 1;
    return (a.name||'').localeCompare(b.name||'');
  });
  return {products,customers,suppliers,categories};
}
export async function history(kind,filters,page=0) {
  const f=formats[kind];
  let query=supabase.from(f.table).select('*',{count:'exact'}).order(f.date,{ascending:false}).order('created_at',{ascending:false}).order('id');
  if(['sales','purchases','expenses'].includes(kind)&&filters.status!=='all')query=filters.status==='deleted'?query.not('deleted_at','is',null):query.is('deleted_at',null);
  if(filters.from)query=query.gte(f.date,filters.from);
  if(filters.to)query=query.lte(f.date,filters.to);
  if(filters.search.trim())query=query.ilike(f.search,`%${filters.search.trim().replace(/[%_\\]/g,'\\$&')}%`);
  if(filters.category)query=query.eq('category_id',filters.category);
  const {data,error,count}=await query.range(page*25,page*25+24);
  if(error)throw error;
  return {rows:data,count};
}
export async function detail(kind,id) {
  const f=formats[kind];
  const {data,error}=await supabase.from(f.table).select('*').eq('id',id).single();
  if(error)throw error;
  const items=kind==='sales'?await allRows('sale_items',q=>q.eq('sale_id',id)):kind==='purchases'?await allRows('purchase_items',q=>q.eq('purchase_id',id)):[];
  const payments=kind==='sales'?await allRows('customer_payments',q=>q.eq('sale_id',id)):kind==='purchases'?await allRows('supplier_payments',q=>q.eq('purchase_id',id)):[];
  return {record:data,items,payments};
}
export async function movements(productId,page=0) {
  const {data,error,count}=await supabase.from('stock_movements').select('*',{count:'exact'}).eq('product_id',productId).order('posting_number',{ascending:false}).range(page*25,page*25+24);
  if(error)throw error;
  return {rows:data,count};
}
export async function execute(request) {
 try {
  const response=await supabase.rpc('execute_operation',{p_kind:request.kind,p_request_id:request.id,p_payload:request.payload});
  if(response.error){
    const err=new Error(response.error.message||'Unable to save. Please try again.');
    err.uncertain=!response.status || response.status>=500 || !response.error.code;
    throw err;
  }
  return response.data;
 } catch(error) {
   if(typeof error.uncertain!=='boolean')error.uncertain=true;
   throw error;
 }
}

export async function editSale({ requestId, saleId, payload }) {
  const reqId = requestId || crypto.randomUUID();
  const response = await supabase.rpc('edit_sale', {
    p_request_id: reqId,
    p_sale_id: saleId,
    p_payload: payload
  });
  if (response.error) {
    const err = new Error(response.error.message || 'Unable to update sales bill. Please try again.');
    err.code = response.error.code;
    err.uncertain = !response.status || response.status >= 500 || !response.error.code;
    throw err;
  }
  return response.data;
}

export async function updateSaleBill({ saleId, payload, originalSale, catalog, currentUserId }) {
  const formattedPayload = {
    date: payload.date,
    contact_id: payload.contact_id || null,
    name: payload.name || originalSale?.record?.customer_name || '',
    phone: payload.phone || originalSale?.record?.customer_phone || '',
    discount: payload.discount != null && payload.discount !== '' ? String(payload.discount) : '0',
    notes: payload.notes || '',
    items: (payload.items || []).map(it => ({
      id: it.id,
      product_id: it.product_id,
      quantity: Number(it.quantity),
      price: Number(it.price)
    }))
  };

  return await editSale({
    requestId: crypto.randomUUID(),
    saleId,
    payload: formattedPayload
  });
}

export async function syncProductionCementStock() {
  // Direct client-side stock_movements writes are deprecated and removed.
  // All stock ledger mutations are enforced exclusively via database RPCs.
  return Promise.resolve();
}
