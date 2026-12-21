-- Rollback of add_company_suspend_audit_safe.sql: removes the one trigger and function it added.
-- The history lines it already wrote stay in company_audit_log.
BEGIN;
DROP TRIGGER IF EXISTS trg_company_page_status_audit ON public.companies;
DROP FUNCTION IF EXISTS public.company_page_status_audit();
COMMIT;
