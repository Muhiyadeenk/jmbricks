import React, { useEffect, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { Clock, ExternalLink, Eye, RotateCcw, Search, ShoppingBag, Users, Wallet } from 'lucide-react';
import { Badge, Button, Card, EmptyState, Field, SectionTitle, StatCard, Table, number } from '../components';
import { allRows, currency } from './api';
import { displayDate } from './Production';
import {
  filterPendingSales,
  getPaidAmount,
  getPaymentStatus,
  getRemainingAmount,
  summarizePendingSales
} from './pendingSalesHelpers';

export default function PendingSales({ revision, catalog, settings, onViewSale, onGoToSales }) {
  const [rows, setRows] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [search, setSearch] = useState('');
  const [from, setFrom] = useState('');
  const [to, setTo] = useState('');

  useEffect(() => {
    let alive = true;
    setLoading(true);
    setError('');

    allRows('sales_history', q => q.is('deleted_at', null).gt('outstanding_balance', 0))
      .then(data => {
        if (alive) setRows(data || []);
      })
      .catch(err => {
        if (alive) setError(err?.message || 'Unable to load pending sales.');
      })
      .finally(() => {
        if (alive) setLoading(false);
      });

    return () => { alive = false; };
  }, [revision]);

  const customerMap = useMemo(() => {
    const byId = new Map();
    const byName = new Map();
    for (const c of catalog?.customers || []) {
      if (c.id) byId.set(c.id, c);
      if (c.name) byName.set(c.name.trim().toLowerCase(), c);
    }
    return { byId, byName };
  }, [catalog?.customers]);

  function getCustomerMeta(sale) {
    const matched =
      (sale.customer_id && customerMap.byId.get(sale.customer_id)) ||
      (sale.customer_name && customerMap.byName.get(sale.customer_name.trim().toLowerCase())) ||
      null;
    const phone = sale.customer_phone || matched?.phone || '';
    const location = sale.customer_location || matched?.location || matched?.place || matched?.address || '';
    return { phone, location };
  }

  const filteredRows = useMemo(
    () => filterPendingSales(rows, { search, from, to }),
    [rows, search, from, to]
  );

  const summary = useMemo(
    () => summarizePendingSales(filteredRows),
    [filteredRows]
  );

  const hasFilters = Boolean(search.trim() || from || to);
  const currencyCode = settings?.currency || 'INR';

  const columns = [
    {
      key: 'sale_date',
      label: 'Date',
      render: r => (
        <div className="name-cell">
          <strong>{displayDate(r.sale_date)}</strong>
          {r.receipt_number && <small>Bill #S-{r.receipt_number}</small>}
        </div>
      )
    },
    {
      key: 'customer_name',
      label: 'Customer Information',
      render: r => {
        const { phone, location } = getCustomerMeta(r);
        const sub = [phone, location].filter(Boolean).join(' · ');
        return (
          <div className="name-cell">
            <strong>{r.customer_name || 'Cash Customer'}</strong>
            {sub && <small>{sub}</small>}
          </div>
        );
      }
    },
    {
      key: 'total',
      label: 'Total Sales',
      render: r => <strong>{currency(r.total, r.currency || currencyCode)}</strong>
    },
    {
      key: 'paid',
      label: 'Paid Amount',
      render: r => (
        <span style={{ color: '#176B48', fontWeight: 600 }}>
          {currency(getPaidAmount(r), r.currency || currencyCode)}
        </span>
      )
    },
    {
      key: 'outstanding_balance',
      label: 'Remaining Amount',
      render: r => (
        <Badge tone="amber">
          {currency(getRemainingAmount(r), r.currency || currencyCode)}
        </Badge>
      )
    },
    {
      key: 'payment_status',
      label: 'Payment Status',
      render: r => {
        const status = getPaymentStatus(r);
        return <Badge tone={status === 'Partial' ? 'amber' : 'red'}>{status}</Badge>;
      }
    },
    {
      key: 'actions',
      label: 'Actions',
      render: r => (
        <div style={{ display: 'inline-flex', gap: '6px', alignItems: 'center' }} onClick={e => e.stopPropagation()}>
          <Button variant="secondary" title="View sales details" onClick={() => onViewSale(r.id)}>
            <Eye size={14} /> View
          </Button>
          <Button variant="secondary" title="Navigate to Sales page" onClick={() => onGoToSales(r)}>
            <ExternalLink size={14} /> Sales
          </Button>
        </div>
      )
    }
  ];

  return (
    <div className="pending-sales-page">
      <div className="stats-grid pending-sales-stats-grid" style={{ marginBottom: '16px' }}>
        <StatCard
          label="Total Outstanding Amount"
          value={currency(summary.totalOutstanding, currencyCode)}
          icon={Wallet}
          tone="amber"
          foot={`Remaining balance across ${summary.count} ${summary.count === 1 ? 'sale' : 'sales'}`}
        />
        <StatCard
          label="Total Pending Sales"
          value={number(summary.count)}
          icon={Clock}
          tone="amber"
          foot={`${summary.partialCount} partial · ${summary.unpaidCount} pending`}
        />
        <StatCard
          label="Customers with Pending Payments"
          value={number(summary.uniqueCustomerCount)}
          icon={Users}
          tone="neutral"
          foot="Customers with remaining balance > ₹0"
        />
      </div>

      <div className="toolbar filter-toolbar">
        <div className="filter-date-row">
          <Field
            label="From Date"
            type="date"
            value={from}
            onChange={e => setFrom(e.target.value)}
          />
          <Field
            label="To Date"
            type="date"
            min={from}
            value={to}
            onChange={e => setTo(e.target.value)}
          />
        </div>
        <div className="filter-action-row">
          <div className="search">
            <Search size={18} />
            <input
              aria-label="Search pending sales by customer name"
              placeholder="Search customer name…"
              value={search}
              onChange={e => setSearch(e.target.value)}
            />
          </div>
          {hasFilters && (
            <Button
              type="button"
              variant="secondary"
              onClick={() => { setSearch(''); setFrom(''); setTo(''); }}
            >
              <RotateCcw size={14} /> Clear Filters
            </Button>
          )}
        </div>
      </div>

      <Card>
        <SectionTitle
          title="Pending Sales"
          subtitle={`${summary.count} ${summary.count === 1 ? 'sale' : 'sales'} with outstanding balance · Total: ${currency(summary.totalOutstanding, currencyCode)}`}
          action={
            <Link className="btn secondary" to="/sales">
              <ShoppingBag size={15} /> Go to Sales
            </Link>
          }
        />

        {loading ? (
          <div className="empty" role="status">Loading pending sales…</div>
        ) : error ? (
          <p className="auth-error" role="alert">{error}</p>
        ) : filteredRows.length === 0 ? (
          <EmptyState
            title={hasFilters ? 'No matching pending sales' : 'No pending sales'}
            description={
              hasFilters
                ? 'Try clearing or adjusting the customer search or date range.'
                : 'All active sales records are fully paid.'
            }
          />
        ) : (
          <>
            <div className="pending-sales-desktop-table">
              <Table rows={filteredRows} columns={columns} />
            </div>

            <div className="pending-sales-mobile-cards">
              {filteredRows.map(r => {
                const { phone, location } = getCustomerMeta(r);
                const status = getPaymentStatus(r);
                const paid = getPaidAmount(r);
                const remaining = getRemainingAmount(r);
                const rowCurrency = r.currency || currencyCode;

                return (
                  <div className="purchase-card" key={r.id}>
                    <div className="purchase-card-header">
                      <div>
                        <div className="purchase-card-supplier">{r.customer_name || 'Cash Customer'}</div>
                        <div className="purchase-card-date">
                          {displayDate(r.sale_date)}
                          {r.receipt_number ? ` · Bill #S-${r.receipt_number}` : ''}
                        </div>
                        {(phone || location) && (
                          <div className="purchase-card-date">
                            {[phone, location].filter(Boolean).join(' · ')}
                          </div>
                        )}
                      </div>
                      <Badge tone={status === 'Partial' ? 'amber' : 'red'}>{status}</Badge>
                    </div>

                    <div className="purchase-card-grid">
                      <div className="purchase-card-stat">
                        <span className="purchase-card-label">Total Sales</span>
                        <strong className="purchase-card-val total-amount">{currency(r.total, rowCurrency)}</strong>
                      </div>
                      <div className="purchase-card-stat">
                        <span className="purchase-card-label">Paid Amount</span>
                        <strong className="purchase-card-val" style={{ color: '#176B48' }}>{currency(paid, rowCurrency)}</strong>
                      </div>
                      <div className="purchase-card-stat full-width">
                        <span className="purchase-card-label">Remaining Amount</span>
                        <strong className="purchase-card-val balance-due">{currency(remaining, rowCurrency)}</strong>
                      </div>
                    </div>

                    <div className="purchase-card-actions">
                      <Button variant="secondary" onClick={() => onViewSale(r.id)}>
                        <Eye size={15} /> View
                      </Button>
                      <Button variant="secondary" onClick={() => onGoToSales(r)}>
                        <ExternalLink size={15} /> Sales
                      </Button>
                    </div>
                  </div>
                );
              })}
            </div>
          </>
        )}
      </Card>
    </div>
  );
}
