// Exact integer-cent preview for two-decimal prices. The database is authoritative.
export function cents(value) {
  const text=String(value);
  if(!/^\d+(\.\d{0,2})?$/.test(text)) return null;
  const [whole,decimal='']=text.split('.');
  return BigInt(whole)*100n+BigInt(decimal.padEnd(2,'0'));
}
export function lineCents(quantity,price) {
  if(!/^\d+(\.\d{0,3})?$/.test(String(quantity)))return null;
  const priceCents=cents(price); if(priceCents===null)return null;
  const [whole,decimal='']=String(quantity).split('.');
  const thousandths=BigInt(whole)*1000n+BigInt(decimal.padEnd(3,'0'));
  return (thousandths*priceCents+500n)/1000n;
}
export function totals(items,discount='0',paid='0') {
  const lines=items.map(item=>lineCents(item.quantity,item.price));
  const d=cents(discount===''||discount==null?'0':discount),p=cents(paid===''||paid==null?'0':paid);
  if(lines.includes(null)||d===null||p===null)return null;
  const subtotal=lines.reduce((a,b)=>a+b,0n), total=subtotal-d;
  return {subtotal:Number(subtotal)/100,total:Number(total)/100,balance:Number(total-p)/100,valid:d<=subtotal&&p<=total};
}
export function quantityRules(unit) {
  return ['brick','piece','bag'].includes(unit) ? {min:'1',step:'1'} : {min:'0.001',step:'0.001'};
}
export function calculateAvailableStock({ totalProduced = 0, totalSold = 0, totalRejected = 0, otherAdjustments = 0 } = {}) {
  // Available Stock = Total Production − Total Sold − Rejected Bricks + Other Receipts/Adjustments
  return Math.max(0, Number(totalProduced || 0) - Number(totalSold || 0) - Number(totalRejected || 0) + Number(otherAdjustments || 0));
}

export function calculateRawMaterialStock({ totalPurchased = 0, totalConsumed = 0, otherAdjustments = 0 } = {}) {
  // Available Stock = Total Purchased − Consumed in Production + Other Valid Stock Adjustments
  return Math.max(0, Number(totalPurchased || 0) - Number(totalConsumed || 0) + Number(otherAdjustments || 0));
}

// Cement consumption lines-per-sack ratio based on JM Bricks production records:
// Standard: 150 lines uses 18 sacks (~8.33 lines per sack)
export const CEMENT_LINES_PER_SACK = {
  4: 7.27, // 4-inch (8 bricks/line): ~58 bricks/sack -> 371 lines = 51 sacks
  5: 8.56, // 5-inch (6 bricks/line): ~51 bricks/sack -> 951 lines = 111 sacks
  6: 8.33, // 6-inch (5 bricks/line): ~42 bricks/sack -> 150 lines = 18 sacks
  8: 8.33, // 8-inch (4 bricks/line): ~33-34 bricks/sack -> 150 lines = 18 sacks
};

export function calculateCementConsumption(size, lines) {
  const l = Number(lines || 0);
  if (l <= 0) return 0;
  const ratio = CEMENT_LINES_PER_SACK[Number(size)] || 8.33;
  return Math.max(1, Math.round(l / ratio));
}

export function validateCementStock({ availableCement = 0, cementNeeded = 0 } = {}) {
  const avail = Number(availableCement || 0);
  const needed = Number(cementNeeded || 0);
  const sufficient = avail >= needed;
  const balanceAfter = avail - needed;
  return {
    available: avail,
    needed,
    sufficient,
    balanceAfter,
    canProceed: sufficient && balanceAfter >= 0,
    errorMessage: sufficient ? null : `Insufficient cement stock! Production requires ${needed} bags of cement, but only ${avail} bags are available in stock. Cannot allow cement stock to become negative.`
  };
}

/**
 * Extracts unique brick sizes from sales bill items, catalog lookup, or fallback row.
 * Handles 5 Inch, 8 Inch, 4 Inch, 6 Inch or other brick sizes.
 * Returns sorted array of sizes, e.g. ['5 Inch'], ['8 Inch'], ['5 Inch', '8 Inch'].
 */
export function getSaleBrickSizes(items = [], catalog = null, fallbackRow = null) {
  const sizeSet = new Set();

  function matchSize(val) {
    if (val == null) return null;
    const s = String(val).trim().toLowerCase();
    if (!s) return null;
    // 5 Inch / JM-5
    if (s === '5' || s === '5-inch' || s === '5 inch' || s === '5inch' || s.includes('jm-5') || s.includes('5-inch') || s.includes('5 inch') || s.includes('5inch')) {
      return '5 Inch';
    }
    // 8 Inch / JM-8
    if (s === '8' || s === '8-inch' || s === '8 inch' || s === '8inch' || s.includes('jm-8') || s.includes('8-inch') || s.includes('8 inch') || s.includes('8inch')) {
      return '8 Inch';
    }
    // 4 Inch / JM-4
    if (s === '4' || s === '4-inch' || s === '4 inch' || s === '4inch' || s.includes('jm-4') || s.includes('4-inch') || s.includes('4 inch')) {
      return '4 Inch';
    }
    // 6 Inch / JM-6
    if (s === '6' || s === '6-inch' || s === '6 inch' || s === '6inch' || s.includes('jm-6') || s.includes('6-inch') || s.includes('6 inch')) {
      return '6 Inch';
    }
    const m = s.match(/(\d+)\s*-?\s*inch/);
    if (m) {
      return `${m[1]} Inch`;
    }
    return null;
  }

  (items || []).forEach(it => {
    // Skip deleted or zeroed lines
    if (it.quantity != null && Number(it.quantity) <= 0) return;

    let detected = null;
    if (catalog?.products?.length && it.product_id) {
      const p = catalog.products.find(prod => prod.id === it.product_id);
      if (p) {
        detected = matchSize(p.brick_size) || matchSize(p.size_label) || matchSize(p.code) || matchSize(p.name);
      }
    }
    if (!detected) {
      detected = matchSize(it.size_label) || matchSize(it.product_code) || matchSize(it.product_name) || matchSize(it.description);
    }
    if (detected) sizeSet.add(detected);
  });

  if (sizeSet.size === 0 && fallbackRow) {
    const fromRow = matchSize(fallbackRow.product) || matchSize(fallbackRow.product_name) || matchSize(fallbackRow.size_label) || matchSize(fallbackRow.description);
    if (fromRow) sizeSet.add(fromRow);
  }

  const order = ['4 Inch', '5 Inch', '6 Inch', '8 Inch'];
  return Array.from(sizeSet).sort((a, b) => {
    const ia = order.indexOf(a);
    const ib = order.indexOf(b);
    if (ia !== -1 && ib !== -1) return ia - ib;
    return a.localeCompare(b);
  });
}
