/**
 * Pure helpers for filtering, sorting, and summarizing Pending Sales records.
 * Reuses existing sales_history fields without modifying sales calculations.
 */

export function getRemainingAmount(sale) {
  if (!sale) return 0;
  if (sale.outstanding_balance != null) {
    const val = Number(sale.outstanding_balance);
    return Number.isFinite(val) ? val : 0;
  }
  const total = Number(sale.total || 0);
  const paid = Number(sale.amount_received ?? sale.paid ?? 0);
  const diff = total - paid;
  return Number.isFinite(diff) ? Math.max(0, diff) : 0;
}

export function getPaidAmount(sale) {
  if (!sale) return 0;
  if (sale.amount_received != null) {
    const val = Number(sale.amount_received);
    return Number.isFinite(val) ? val : 0;
  }
  if (sale.paid != null) {
    const val = Number(sale.paid);
    return Number.isFinite(val) ? val : 0;
  }
  const total = Number(sale.total || 0);
  const remaining = getRemainingAmount(sale);
  const diff = total - remaining;
  return Number.isFinite(diff) ? Math.max(0, diff) : 0;
}

export function getPaymentStatus(sale) {
  const remaining = getRemainingAmount(sale);
  if (remaining <= 0) return 'Paid';
  const paid = getPaidAmount(sale);
  return paid > 0 ? 'Partial' : 'Pending';
}

export function filterPendingSales(rows = [], { search = '', from = '', to = '' } = {}) {
  const q = String(search || '').trim().toLowerCase();

  return rows
    .filter(r => {
      if (!r || r.deleted_at) return false;
      if (getRemainingAmount(r) <= 0) return false;

      const saleDate = r.sale_date || r.date || '';
      if (from && saleDate < from) return false;
      if (to && saleDate > to) return false;

      if (q) {
        const name = String(r.customer_name || r.name || '').toLowerCase();
        const phone = String(r.customer_phone || '').toLowerCase();
        const receipt = r.receipt_number != null ? `s-${r.receipt_number}`.toLowerCase() : String(r.id || '').toLowerCase();
        if (!name.includes(q) && !phone.includes(q) && !receipt.includes(q)) {
          return false;
        }
      }

      return true;
    })
    .sort((a, b) => {
      const dateA = a.sale_date || a.date || '';
      const dateB = b.sale_date || b.date || '';
      if (dateA !== dateB) return dateB.localeCompare(dateA);

      const createdA = a.created_at || '';
      const createdB = b.created_at || '';
      if (createdA !== createdB) return createdB.localeCompare(createdA);

      return String(b.id || '').localeCompare(String(a.id || ''));
    });
}

export function summarizePendingSales(rows = []) {
  let totalOutstanding = 0;
  let partialCount = 0;
  let unpaidCount = 0;
  const customers = new Set();

  for (const row of rows) {
    const remaining = getRemainingAmount(row);
    if (remaining <= 0) continue;

    totalOutstanding += remaining;
    if (getPaymentStatus(row) === 'Partial') {
      partialCount += 1;
    } else {
      unpaidCount += 1;
    }

    const customerKey = row.customer_id
      ? `id:${row.customer_id}`
      : `name:${String(row.customer_name || row.name || 'Cash Customer').trim().toLowerCase()}`;
    customers.add(customerKey);
  }

  return {
    count: rows.length,
    totalOutstanding,
    partialCount,
    unpaidCount,
    uniqueCustomerCount: customers.size
  };
}
