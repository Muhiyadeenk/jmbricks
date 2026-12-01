import test from 'node:test';
import assert from 'node:assert/strict';
import React from 'react';
import ReactDOMServer from 'react-dom/server';
import esbuild from 'esbuild';
import fs from 'node:fs';
import {
  filterPendingSales,
  getPaidAmount,
  getPaymentStatus,
  getRemainingAmount,
  summarizePendingSales
} from '../src/operations/pendingSalesHelpers.js';
import * as pendingSalesHelpers from '../src/operations/pendingSalesHelpers.js';

const sampleRows = [
  {
    id: 's-1',
    receipt_number: 101,
    sale_date: '2026-10-10',
    customer_id: 'c-1',
    customer_name: 'Rahman Constructions',
    customer_phone: '9876543210',
    total: 25000,
    amount_received: 25000,
    outstanding_balance: 0,
    deleted_at: null
  },
  {
    id: 's-2',
    receipt_number: 102,
    sale_date: '2026-10-12',
    customer_id: 'c-2',
    customer_name: 'A K Builders',
    customer_phone: '9446663786',
    total: 16800,
    amount_received: 10000,
    outstanding_balance: 6800,
    deleted_at: null
  },
  {
    id: 's-3',
    receipt_number: 103,
    sale_date: '2026-10-14',
    customer_id: 'c-3',
    customer_name: 'Greenfield Homes',
    customer_phone: '9123456789',
    total: 30400,
    amount_received: 0,
    outstanding_balance: 30400,
    deleted_at: null
  },
  {
    id: 's-4',
    receipt_number: 104,
    sale_date: '2026-10-15',
    customer_id: 'c-2',
    customer_name: 'A K Builders',
    customer_phone: '9446663786',
    total: 12000,
    amount_received: 0,
    outstanding_balance: 12000,
    deleted_at: '2026-10-16T00:00:00Z'
  }
];

test('excludes fully paid and deleted sales, keeps only remaining > 0', () => {
  const result = filterPendingSales(sampleRows);
  assert.equal(result.length, 2);
  assert.deepEqual(result.map(r => r.id), ['s-3', 's-2']);
});

test('computes paid amount, remaining amount, and payment status', () => {
  assert.equal(getPaidAmount(sampleRows[1]), 10000);
  assert.equal(getRemainingAmount(sampleRows[1]), 6800);
  assert.equal(getPaymentStatus(sampleRows[1]), 'Partial');

  assert.equal(getPaidAmount(sampleRows[2]), 0);
  assert.equal(getRemainingAmount(sampleRows[2]), 30400);
  assert.equal(getPaymentStatus(sampleRows[2]), 'Pending');

  assert.equal(getPaymentStatus(sampleRows[0]), 'Paid');
});

test('filters pending sales by customer name and date range', () => {
  const byName = filterPendingSales(sampleRows, { search: 'greenfield' });
  assert.deepEqual(byName.map(r => r.id), ['s-3']);

  const byDate = filterPendingSales(sampleRows, { from: '2026-10-11', to: '2026-10-13' });
  assert.deepEqual(byDate.map(r => r.id), ['s-2']);
});

test('summarizes total pending sales, outstanding amount, and unique customers', () => {
  const pendingWithDuplicateCustomer = [
    ...filterPendingSales(sampleRows),
    {
      id: 's-5',
      sale_date: '2026-10-16',
      customer_id: 'c-2',
      customer_name: 'A K Builders',
      total: 8000,
      amount_received: 2000,
      outstanding_balance: 6000,
      deleted_at: null
    }
  ];

  const summary = summarizePendingSales(pendingWithDuplicateCustomer);
  assert.equal(summary.count, 3);
  assert.equal(summary.totalOutstanding, 43200);
  assert.equal(summary.partialCount, 2);
  assert.equal(summary.unpaidCount, 1);
  assert.equal(summary.uniqueCustomerCount, 2);
});

test('PendingSales component renders without errors', () => {
  const code = esbuild.transformSync(fs.readFileSync('src/operations/PendingSales.jsx', 'utf8'), {
    loader: 'jsx',
    format: 'cjs'
  }).code;

  const m = { exports: {} };
  const req = (name) => {
    if (name === 'react') return React;
    if (name === 'react-router-dom') return { Link: ({ children, to }) => React.createElement('a', { href: to }, children) };
    if (name === 'lucide-react') return new Proxy({}, { get: () => () => null });
    if (name === '../components') {
      return {
        Badge: ({ children }) => React.createElement('span', null, children),
        Button: ({ children }) => React.createElement('button', null, children),
        Card: ({ children }) => React.createElement('div', null, children),
        EmptyState: ({ title }) => React.createElement('div', null, title),
        Field: ({ label }) => React.createElement('label', null, label),
        SectionTitle: ({ title, subtitle }) => React.createElement('div', null, title, subtitle),
        StatCard: ({ label, value }) => React.createElement('div', null, label, value),
        Table: () => React.createElement('table', null),
        number: (v) => String(v)
      };
    }
    if (name === './api') return { allRows: () => Promise.resolve([]), currency: (v) => `₹${v}` };
    if (name === './Production') return { displayDate: (d) => d || '—' };
    if (name === './pendingSalesHelpers') return pendingSalesHelpers;
    return {};
  };

  const fn = new Function('require', 'module', 'exports', code);
  fn(req, m, m.exports);
  const PendingSales = m.exports.default;

  const html = ReactDOMServer.renderToString(
    React.createElement(PendingSales, {
      revision: 0,
      catalog: { customers: [] },
      settings: { currency: 'INR', timezone: 'Asia/Kolkata' },
      onViewSale: () => {},
      onGoToSales: () => {}
    })
  );

  assert.match(html, /Total Outstanding Amount/);
  assert.match(html, /Total Pending Sales/);
  assert.match(html, /Customers with Pending Payments/);
});
