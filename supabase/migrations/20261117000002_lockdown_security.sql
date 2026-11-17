-- ============================================================================
-- Migration 2: Lock Down Access (Revoke Client Direct Writes & Enforce Immutability)
-- File: supabase/migrations/20261117000002_lockdown_security.sql
-- ============================================================================

-- 1. Drop "Allow anon all on ..." policies on EVERY public table where they exist
DO $$
DECLARE
    pol RECORD;
BEGIN
    FOR pol IN
        SELECT schemaname, tablename, policyname
        FROM pg_policies
        WHERE schemaname = 'public'
          AND (
              policyname ILIKE '%Allow anon all%'
              OR policyname ILIKE '%anon all%'
              OR policyname ILIKE '%anon%'
          )
    LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON %I.%I', pol.policyname, pol.schemaname, pol.tablename);
        RAISE NOTICE 'Dropped policy % on %.%', pol.policyname, pol.schemaname, pol.tablename;
    END LOOP;
END $$;

-- 2. Revoke ALL privileges from anon on transaction tables
REVOKE ALL ON public.sales, public.sale_items, public.stock_movements,
              public.purchases, public.purchase_items, public.customer_payments,
              public.supplier_payments, public.expenses, public.production_sessions,
              public.production_entries, public.operation_requests FROM anon;

-- 3. Revoke direct write privileges from authenticated on transaction tables
-- All writes must be routed strictly through SECURITY DEFINER RPCs (execute_operation, save_production, edit_sale)
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.sales, public.sale_items, public.stock_movements,
                                          public.purchases, public.purchase_items, public.customer_payments,
                                          public.supplier_payments, public.expenses, public.production_sessions,
                                          public.production_entries, public.operation_requests FROM authenticated;

-- 4. Maintain existing member_read SELECT policies for authenticated users
GRANT SELECT ON public.sales, public.sale_items, public.stock_movements,
                public.purchases, public.purchase_items, public.customer_payments,
                public.supplier_payments, public.expenses, public.production_sessions,
                public.production_entries, public.operation_requests TO authenticated;

-- 5. Attach immutability trigger on stock_movements using private.prevent_stock_history_edit
DROP TRIGGER IF EXISTS trg_prevent_stock_history_edit ON public.stock_movements;
CREATE TRIGGER trg_prevent_stock_history_edit
BEFORE UPDATE OR DELETE ON public.stock_movements
FOR EACH ROW
EXECUTE FUNCTION private.prevent_stock_history_edit();

-- 6. Ensure RLS is active on all transaction tables (Supabase Security Advisor requirement)
ALTER TABLE public.sales ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sale_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.expenses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.operation_requests ENABLE ROW LEVEL SECURITY;

-- 7. Fix search_path on all SECURITY DEFINER functions (Supabase Security Advisor requirement)
DO $$
DECLARE
    func RECORD;
BEGIN
    FOR func IN
        SELECT proname, oid::regprocedure AS signature
        FROM pg_proc
        WHERE pronamespace = 'public'::regnamespace
          AND prosecdef = true
    LOOP
        EXECUTE format('ALTER FUNCTION %s SET search_path = ''''', func.signature);
        RAISE NOTICE 'Secured search_path for SECURITY DEFINER function %', func.signature;
    END LOOP;
END $$;
