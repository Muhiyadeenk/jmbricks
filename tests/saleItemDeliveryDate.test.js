import test from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import ReactDOMServer from 'react-dom/server';
import esbuild from 'esbuild';
import fs from 'node:fs';
import * as locationHelpers from '../src/operations/locationHelpers.js';
import { buildInvoicePdfBytes } from '../src/operations/pdfInvoiceGenerator.js';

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
    { id: 'p6', name: '6-inch Brick', code: 'JM-6', kind: 'finished_brick', is_active: true, selling_price: '42', brick_size: 6, available_quantity: 1500 }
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
