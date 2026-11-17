-- ============================================================================
-- Migration 3: Correct 5-Inch Brick (JM-5) Stock (SHOW FIRST - DO NOT RUN UNTIL USER SAYS YES)
-- File: supabase/migrations/20261117000003_reconcile_existing_jm5_stock.sql
-- ============================================================================
-- Pre-conditions:
-- JM-5 ledger shows 4,022. It should be 3,032 because three edited sales were never deducted:
--   - Receipt 19 (Kk manu): -150
--   - Receipt 33 (kakkadampuram 856): -240
--   - Receipt 41 (musthafa capital): -600
-- Total reduction: -990.
-- Final JM-5 balance will be 3,032.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- PRE-CHECK: Confirm JM-5 balance before execution (must be 4,022)
-- ----------------------------------------------------------------------------
SELECT 
    p.code,
    p.name,
    sm.posting_number,
    sm.movement_date,
    sm.balance_after AS current_ledger_balance
FROM public.products p
JOIN public.stock_movements sm ON sm.product_id = p.id
WHERE p.code = 'JM-5'
ORDER BY sm.posting_number DESC
LIMIT 1;

-- ----------------------------------------------------------------------------
-- EXECUTION: Post three adjustment movements via public.execute_operation
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    v_owner_id uuid := '631e8bd7-7f52-4119-bade-caa73a851f1d';
    v_jm5_id uuid := '29bb567f-8867-407f-9172-2e64040e2264';
    v_today date := CURRENT_DATE;
BEGIN
    -- Set session auth context so execute_operation recognizes the active owner
    PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);
    PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', v_owner_id, 'role', 'authenticated')::text, true);

    -- 1. Receipt 19 (Kk manu): -150
    PERFORM public.execute_operation(
        'adjustment',
        gen_random_uuid(),
        jsonb_build_object(
            'product_id', v_jm5_id,
            'direction', 'remove',
            'quantity', 150,
            'date', v_today,
            'reason', 'Correct undeducted sale edit, receipt 19',
            'currency', 'INR'
        )
    );

    -- 2. Receipt 33 (kakkadampuram 856): -240
    PERFORM public.execute_operation(
        'adjustment',
        gen_random_uuid(),
        jsonb_build_object(
            'product_id', v_jm5_id,
            'direction', 'remove',
            'quantity', 240,
            'date', v_today,
            'reason', 'Correct undeducted sale edit, receipt 33',
            'currency', 'INR'
        )
    );

    -- 3. Receipt 41 (musthafa capital): -600
    PERFORM public.execute_operation(
        'adjustment',
        gen_random_uuid(),
        jsonb_build_object(
            'product_id', v_jm5_id,
            'direction', 'remove',
            'quantity', 600,
            'date', v_today,
            'reason', 'Correct undeducted sale edit, receipt 41',
            'currency', 'INR'
        )
    );
END $$;

-- ----------------------------------------------------------------------------
-- POST-CHECK: Confirm JM-5 balance after execution (must be 3,032)
-- ----------------------------------------------------------------------------
SELECT 
    p.code,
    p.name,
    sm.posting_number,
    sm.movement_date,
    sm.movement_type,
    sm.quantity_change,
    sm.balance_after AS new_ledger_balance,
    sm.reason
FROM public.products p
JOIN public.stock_movements sm ON sm.product_id = p.id
WHERE p.code = 'JM-5'
ORDER BY sm.posting_number DESC
LIMIT 4;
