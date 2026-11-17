-- ============================================================================
-- Migration 4: Reconciliation & Ledger Integrity Verification Views
-- File: supabase/migrations/20261117000004_reconciliation_views.sql
-- ============================================================================

-- View (a): Active sale_items whose quantity differs from net stock deducted
-- Compares active sale_item.quantity with net stock movements (original sale movement + edit adjustments).
-- MUST return 0 rows after reconciliation.
CREATE OR REPLACE VIEW public.v_reconciliation_sale_items AS
SELECT
    si.id AS sale_item_id,
    s.id AS sale_id,
    s.receipt_number,
    s.sale_date,
    p.id AS product_id,
    p.code AS product_code,
    p.name AS product_name,
    si.quantity AS sale_item_quantity,
    COALESCE(SUM(-sm.quantity_change), 0) AS net_stock_deducted,
    si.quantity - COALESCE(SUM(-sm.quantity_change), 0) AS discrepancy
FROM public.sale_items si
JOIN public.sales s ON s.id = si.sale_id AND s.deleted_at IS NULL
JOIN public.products p ON p.id = si.product_id
LEFT JOIN public.stock_movements sm ON (
    sm.sale_item_id = si.id
    OR (
        sm.movement_type = 'adjustment'
        AND sm.product_id = si.product_id
        AND (
            sm.reason ILIKE '%receipt ' || s.receipt_number || '%'
            OR sm.reason ILIKE '%receipt #' || s.receipt_number || '%'
            OR sm.reason ILIKE '%sale #' || s.receipt_number || '%'
        )
    )
)
GROUP BY si.id, s.id, s.receipt_number, s.sale_date, p.id, p.code, p.name, si.quantity
HAVING si.quantity <> COALESCE(SUM(-sm.quantity_change), 0);

-- View (b): Products where ledger chain is broken or balance_after does not match sum of movements
-- Identifies broken balance_after chains (where a row's balance != prev_balance + quantity_change)
-- or overall sum(quantity_change) != latest balance_after.
-- MUST return ONLY JM-8 and RM-BABYMETAL rows until owner count is completed.
CREATE OR REPLACE VIEW public.v_broken_ledger_chains AS
WITH movement_chains AS (
    SELECT 
        sm.posting_number,
        sm.product_id,
        p.code AS product_code,
        p.name AS product_name,
        sm.movement_date,
        sm.movement_type,
        sm.quantity_change,
        sm.balance_after,
        LAG(sm.balance_after, 1, 0) OVER (PARTITION BY sm.product_id ORDER BY sm.posting_number) AS prev_balance_after,
        LAG(sm.balance_after, 1, 0) OVER (PARTITION BY sm.product_id ORDER BY sm.posting_number) + sm.quantity_change AS expected_balance_after,
        sm.reason
    FROM public.stock_movements sm
    JOIN public.products p ON p.id = sm.product_id
),
chain_breaks AS (
    SELECT 
        product_id,
        product_code,
        product_name,
        COUNT(*) AS broken_links_count,
        jsonb_agg(
            jsonb_build_object(
                'posting_number', posting_number,
                'movement_date', movement_date,
                'movement_type', movement_type,
                'quantity_change', quantity_change,
                'prev_balance', prev_balance_after,
                'expected_balance', expected_balance_after,
                'actual_balance', balance_after,
                'discrepancy', balance_after - expected_balance_after,
                'reason', reason
            )
        ) AS break_details
    FROM movement_chains
    WHERE balance_after <> expected_balance_after
    GROUP BY product_id, product_code, product_name
),
totals_mismatch AS (
    SELECT 
        sm.product_id,
        p.code AS product_code,
        p.name AS product_name,
        SUM(sm.quantity_change) AS sum_movements,
        (SELECT balance_after FROM public.stock_movements WHERE product_id = sm.product_id ORDER BY posting_number DESC LIMIT 1) AS latest_balance_after
    FROM public.stock_movements sm
    JOIN public.products p ON p.id = sm.product_id
    GROUP BY sm.product_id, p.code, p.name
    HAVING SUM(sm.quantity_change) <> (SELECT balance_after FROM public.stock_movements WHERE product_id = sm.product_id ORDER BY posting_number DESC LIMIT 1)
)
SELECT 
    COALESCE(cb.product_code, tm.product_code) AS product_code,
    COALESCE(cb.product_name, tm.product_name) AS product_name,
    COALESCE(cb.broken_links_count, 0) AS broken_links_count,
    tm.sum_movements,
    tm.latest_balance_after,
    COALESCE(tm.latest_balance_after - tm.sum_movements, 0) AS balance_discrepancy,
    cb.break_details
FROM chain_breaks cb
FULL OUTER JOIN totals_mismatch tm ON tm.product_id = cb.product_id;

GRANT SELECT ON public.v_reconciliation_sale_items TO authenticated;
GRANT SELECT ON public.v_broken_ledger_chains TO authenticated;
