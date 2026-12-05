import test from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import ReactDOMServer from 'react-dom/server';
import esbuild from 'esbuild';
import fs from 'node:fs';
import * as locationHelpers from '../src/operations/locationHelpers.js';
import { buildInvoicePdfBytes } from '../src/operations/pdfInvoiceGenerator.js';

function loadApi(mockRpc) {
  const code = esbuild.transformSync(fs.readFileSync('src/operations/api.js', 'utf8'), {
    loader: 'js',
    format: 'cjs'
  }).code;
  const m = { exports: {} };
  const req = (name) => {
    if (name === '../lib/supabase.js' || name === '../lib/supabase') return { supabase: { rpc: mockRpc } };
    if (name === './calculations.js' || name === './calculations') return { calculateAvailableStock: () => 100, calculateRawMaterialStock: () => 100 };
    return {};
  };
  const fn = new Function('require', 'module', 'exports', code);
  fn(req, m, m.exports);
  return m.exports;
}

function loadComponent(filePath, mockModules = {}) {
  const code = esbuild.transformSync(fs.readFileSync(filePath, 'utf8'), {
    loader: 'jsx',
    format: 'cjs'
  }).code;

  const m = { exports: {} };
  const req = (name) => {
    if (mockModules[name]) return mockModules[name];
    if (name === 'react') return React;
    if (name === 'react-dom') return { createPortal: (node) => node };
    if (name === 'lucide-react') return new Proxy({}, { get: () => () => null });
    if (name === '../components') return {
      Button: ({ children }) => React.createElement('button', null, children),
      Field: ({ label, children, ...props }) => React.createElement('label', null, label, children || React.createElement('input', props)),
      Dialog: ({ title, children }) => React.createElement('div', null, title, children),
      Badge: ({ children }) => React.createElement('span', null, children)
    };
    if (name === './api') return { today: () => '2026-12-01', currency: (v) => `₹${v}` };
    if (name === './calculations') return { totals: () => ({ subtotal: 88400, total: 88400, balance: 0, valid: true }) };
    if (name === '../lib/supabase') return { supabase: { from: () => ({ select: () => ({ order: () => Promise.resolve({ data: [], error: null }) }) }) } };
    if (name === './locationHelpers') return locationHelpers;
    if (name === './pdfInvoiceGenerator.js' || name === './pdfInvoiceGenerator') return { downloadInvoicePdf: async () => {}, shareInvoiceViaWhatsApp: async () => {}, downloadBlob: () => {} };
    if (name === './WhatsAppShareModal') return () => null;
    return {};
  };

  const fn = new Function('require', 'module', 'exports', code);
  fn(req, m, m.exports);
  return m.exports.default || m.exports;
}

const mockCatalog = {
  products: [
    { id: 'p4', name: '4-inch Brick', code: 'JM-4', kind: 'finished_brick', is_active: true, selling_price: '38', brick_size: 4, available_quantity: 2000 },
    { id: 'p5', name: '5-inch Brick', code: 'JM-5', kind: 'finished_brick', is_active: true, selling_price: '40', brick_size: 5, available_quantity: 3000 },
    { id: 'p6', name: '6-inch Brick', code: 'JM-6', kind: 'finished_brick', is_active: true, selling_price: '42', brick_size: 6, available_quantity: 1500 },
    { id: 'p8', name: '8-inch Brick', code: 'JM-8', kind: 'finished_brick', is_active: true, selling_price: '48', brick_size: 8, available_quantity: 2500 }
  ],
  customers: [{ id: 'c1', name: 'A K Builders', phone: '9446663786', location: 'Kunnumpuram', is_active: true }]
};

const mockSettings = { timezone: 'Asia/Kolkata', currency: 'INR' };

test('SaleForm renders independent Delivery Date (Optional) input per brick item', () => {
  const SaleForm = loadComponent('src/operations/SaleForm.jsx');
  const html = ReactDOMServer.renderToString(
    React.createElement(SaleForm, {
      initial: {
        isEditMode: true,
        saleId: 's1',
        receiptNumber: 201,
        date: '2026-12-01',
        items: [
          { id: 'i1', product_id: 'p4', quantity: '500', price: '38', delivery_date: '2026-11-30' },
          { id: 'i2', product_id: 'p5', quantity: '1000', price: '40', delivery_date: '2026-12-02' },
          { id: 'i3', product_id: 'p6', quantity: '700', price: '42', delivery_date: '' }
        ]
      },
      catalog: mockCatalog,
      settings: mockSettings,
      onSubmit: () => {},
      onClose: () => {}
    })
  );

  assert.match(html, /Delivery Date \(Optional\)/);
  assert.match(html, /value="2026-11-30"/);
  assert.match(html, /value="2026-12-02"/);
  assert.match(html, /Delivery Date for Item #1/);
  assert.match(html, /Delivery Date for Item #2/);
  assert.match(html, /Delivery Date for Item #3/);
});

test('SalesInvoice displays individual item delivery dates and handles empty delivery dates', () => {
  const SalesInvoice = loadComponent('src/operations/SalesInvoice.jsx');
  const html = ReactDOMServer.renderToString(
    React.createElement(SalesInvoice, {
      record: {
        id: 's1',
        receipt_number: 201,
        sale_date: '2026-12-01',
        customer_name: 'A K Builders',
        total: 88400
      },
      items: [
        { id: 'i1', product_id: 'p4', quantity: 500, unit_price: 38, delivery_date: '2026-11-30' },
        { id: 'i2', product_id: 'p5', quantity: 1000, unit_price: 40, delivery_date: '2026-12-02' },
        { id: 'i3', product_id: 'p6', quantity: 700, unit_price: 42, delivery_date: null }
      ],
      payments: [],
      catalog: mockCatalog,
      settings: mockSettings
    })
  );

  assert.match(html, /Delivery Date:/);
  assert.match(html, /30 Nov 2026/);
  assert.match(html, /02 Dec 2026/);
});

test('buildInvoicePdfBytes and WhatsApp message include item delivery dates when present', () => {
  const items = [
    { id: 'i1', product_id: 'p4', quantity: 500, unit_price: 38, delivery_date: '2026-11-30' },
    { id: 'i2', product_id: 'p5', quantity: 1000, unit_price: 40, delivery_date: null }
  ];

  const pdfBytes = buildInvoicePdfBytes({
    record: { id: 's1', receipt_number: 201, sale_date: '2026-12-01', customer_name: 'A K Builders', total: 59000 },
    items,
    catalog: mockCatalog,
    settings: mockSettings
  });
  const pdfText = Buffer.from(pdfBytes).toString('latin1');
  assert.match(pdfText, /\[Del: 30 Nov 2026\]/);

  const { text } = locationHelpers.formatWhatsAppInvoiceMessage({
    record: { id: 's1', receipt_number: 201, sale_date: '2026-12-01' },
    items,
    customerName: 'A K Builders',
    grandTotal: 59000,
    catalog: mockCatalog
  });
  assert.match(text, /2026-11-30/);
});

test('SaleForm and SalesInvoice support multiple deliveries of the same brick size on different dates and locations', () => {
  const SaleForm = loadComponent('src/operations/SaleForm.jsx');
  const formHtml = ReactDOMServer.renderToString(
    React.createElement(SaleForm, {
      initial: {
        isEditMode: true,
        saleId: 's2',
        receiptNumber: 202,
        date: '2026-12-03',
        items: [
          { id: 'i1', product_id: 'p8', quantity: '500', price: '48', delivery_date: '2026-12-05', location: 'Site A' },
          { id: 'i2', product_id: 'p8', quantity: '300', price: '48', delivery_date: '2026-12-08', location: 'Site B' },
          { id: 'i3', product_id: 'p4', quantity: '200', price: '38', delivery_date: '2026-12-10', location: 'Site C' }
        ]
      },
      catalog: mockCatalog,
      settings: mockSettings,
      onSubmit: () => {},
      onClose: () => {}
    })
  );

  assert.match(formHtml, /3.*line\(s\) added/);
  assert.match(formHtml, /1,000.*bricks/);
  assert.match(formHtml, /Remove item 1/);
  assert.match(formHtml, /Remove item 2/);
  assert.match(formHtml, /Remove item 3/);
  assert.match(formHtml, /value="Site A"/);
  assert.match(formHtml, /value="Site B"/);
  assert.match(formHtml, /value="2026-12-05"/);
  assert.match(formHtml, /value="2026-12-08"/);

  const SalesInvoice = loadComponent('src/operations/SalesInvoice.jsx');
  const invHtml = ReactDOMServer.renderToString(
    React.createElement(SalesInvoice, {
      record: { id: 's2', receipt_number: 202, sale_date: '2026-12-03', customer_name: 'A K Builders', total: 46000 },
      items: [
        { id: 'i1', product_id: 'p8', quantity: 500, unit_price: 48, delivery_date: '2026-12-05', delivery_location: 'Site A' },
        { id: 'i2', product_id: 'p8', quantity: 300, unit_price: 48, delivery_date: '2026-12-08', delivery_location: 'Site B' },
        { id: 'i3', product_id: 'p4', quantity: 200, unit_price: 38, delivery_date: '2026-12-10', delivery_location: 'Site C' }
      ],
      payments: [],
      catalog: mockCatalog,
      settings: mockSettings
    })
  );

  assert.match(invHtml, /Site A/);
  assert.match(invHtml, /Site B/);
  assert.match(invHtml, /05 Dec 2026/);
  assert.match(invHtml, /08 Dec 2026/);
  assert.match(invHtml, /Total \(.*3.*items.*\)/);
  assert.match(invHtml, /1,000/);
});

test('updateSaleBill preserves duplicate product_id line items separately in edit_sale RPC payload', async () => {
  let captured = null;
  const api = loadApi(async (fnName, params) => {
    captured = { fnName, params };
    return { data: { id: params.p_sale_id, receipt_number: 202 }, error: null };
  });

  await api.updateSaleBill({
    saleId: 's2',
    payload: {
      date: '2026-12-03',
      contact_id: 'c1',
      name: 'A K Builders',
      phone: '9446663786',
      discount: '0',
      notes: '',
      items: [
        { id: 'i1', product_id: 'p8', quantity: '500', price: '48', delivery_date: '2026-12-05', delivery_location: 'Site A' },
        { id: 'i2', product_id: 'p8', quantity: '300', price: '48', delivery_date: '2026-12-08', delivery_location: 'Site B' }
      ]
    }
  });

  assert.equal(captured.fnName, 'edit_sale');
  assert.equal(captured.params.p_payload.items.length, 2);
  assert.deepEqual(captured.params.p_payload.items[0], {
    id: 'i1',
    product_id: 'p8',
    quantity: 500,
    price: 48,
    delivery_date: '2026-12-05',
    delivery_location: 'Site A'
  });
  assert.deepEqual(captured.params.p_payload.items[1], {
    id: 'i2',
    product_id: 'p8',
    quantity: 300,
    price: 48,
    delivery_date: '2026-12-08',
    delivery_location: 'Site B'
  });
});

test('updateSaleBill forwards paid, payment_method, and supports editing multiple 5-inch brick lines + adding a new 5-inch line', async () => {
  let captured = null;
  const api = loadApi(async (fnName, params) => {
    captured = { fnName, params };
    return { data: { id: params.p_sale_id, receipt_number: 205, total: 53300, paid: 20000, outstanding: 33300 }, error: null };
  });

  const result = await api.updateSaleBill({
    saleId: 's3',
    payload: {
      date: '2026-12-04',
      contact_id: 'c1',
      name: 'A K Builders',
      phone: '9446663786',
      discount: '0',
      paid: '20000',
      payment_method: 'upi',
      notes: '',
      items: [
        { id: 'item-a', product_id: 'p5', quantity: '500', price: '41', delivery_date: '2026-12-05', delivery_location: 'Site 1' },
        { id: 'item-b', product_id: 'p5', quantity: '400', price: '41', delivery_date: '2026-12-09', delivery_location: 'Site 2' },
        { product_id: 'p5', quantity: '400', price: '41', delivery_date: '2026-12-12', delivery_location: 'Site 3' }
      ]
    }
  });

  assert.equal(captured.fnName, 'edit_sale');
  assert.equal(captured.params.p_payload.paid, '20000');
  assert.equal(captured.params.p_payload.payment_method, 'upi');
  assert.equal(captured.params.p_payload.items.length, 3);
  assert.equal(captured.params.p_payload.items[0].id, 'item-a');
  assert.equal(captured.params.p_payload.items[0].quantity, 500);
  assert.equal(captured.params.p_payload.items[1].id, 'item-b');
  assert.equal(captured.params.p_payload.items[1].delivery_date, '2026-12-09');
  assert.equal(captured.params.p_payload.items[2].id, undefined);
  assert.equal(captured.params.p_payload.items[2].quantity, 400);
  assert.equal(result.outstanding, 33300);
});
