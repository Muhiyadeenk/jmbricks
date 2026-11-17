import test from 'node:test';
import assert from 'node:assert/strict';
import esbuild from 'esbuild';
import fs from 'fs';

// Load api.js with mocked supabase to verify editSale and updateSaleBill behavior
function loadApi(mockRpc) {
  const code = esbuild.transformSync(fs.readFileSync('src/operations/api.js', 'utf8'), {
    loader: 'js',
    format: 'cjs'
  }).code;

  const m = { exports: {} };
  const req = (name) => {
    if (name === '../lib/supabase.js' || name === '../lib/supabase') {
      return {
        supabase: {
          rpc: mockRpc,
          from: () => { throw new Error('Direct table writes are strictly prohibited; writes must use RPC'); }
        }
      };
    }
    if (name === './calculations.js' || name === './calculations') {
      return {
        calculateAvailableStock: () => 100,
        calculateRawMaterialStock: () => 100
      };
    }
    return {};
  };

  const fn = new Function('require', 'module', 'exports', code);
  fn(req, m, m.exports);
  return m.exports;
}

test('updateSaleBill formats payload and invokes edit_sale RPC atomically', async () => {
  let rpcCalledWith = null;
  const mockRpc = async (fnName, params) => {
    rpcCalledWith = { fnName, params };
    return { data: { id: params.p_sale_id, receipt_number: 19, total: 20000 }, error: null };
  };

  const api = loadApi(mockRpc);

  const saleId = '0dec4feb-6ee5-4a20-a96d-ca2ddd328ffc';
  const payload = {
    date: '2026-11-17',
    contact_id: '11111111-1111-1111-1111-111111111111',
    name: 'Customer A',
    phone: '9876543210',
    discount: '500',
    notes: 'Urgent delivery',
    items: [
      { id: 'item-1', product_id: 'prod-jm5', quantity: '300', price: '40' }
    ]
  };

  const result = await api.updateSaleBill({
    saleId,
    payload,
    originalSale: { record: { customer_name: 'Customer A' } }
  });

  assert.equal(rpcCalledWith.fnName, 'edit_sale');
  assert.equal(rpcCalledWith.params.p_sale_id, saleId);
  assert.equal(typeof rpcCalledWith.params.p_request_id, 'string');
  assert.deepEqual(rpcCalledWith.params.p_payload, {
    date: '2026-11-17',
    contact_id: '11111111-1111-1111-1111-111111111111',
    name: 'Customer A',
    phone: '9876543210',
    discount: '500',
    notes: 'Urgent delivery',
    items: [
      { id: 'item-1', product_id: 'prod-jm5', quantity: 300, price: 40 }
    ]
  });
  assert.equal(result.receipt_number, 19);
});

test('editSale propagates error from edit_sale RPC', async () => {
  const mockRpc = async () => ({
    data: null,
    error: { message: 'Insufficient stock for JM-5 (5-inch Brick). Available: 100, requested change: -150', code: 'P0001' }
  });

  const api = loadApi(mockRpc);

  await assert.rejects(
    async () => {
      await api.editSale({
        requestId: 'req-1',
        saleId: 'sale-1',
        payload: { items: [] }
      });
    },
    {
      message: 'Insufficient stock for JM-5 (5-inch Brick). Available: 100, requested change: -150'
    }
  );
});
