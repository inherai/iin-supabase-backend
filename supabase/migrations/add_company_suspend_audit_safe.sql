-- ============================================================
-- Company pages: suspending a page is recorded — SELF-CHECKING (2026-11-20). Run in the SQL Editor.
-- Needs add_company_pages_core_safe.sql.
--
-- Duallin admins suspend a page and bring it back from /dualldmin/companies (through
-- admin_update_company, as every admin edit of a page). Taking a page owner-less or giving it
-- an owner is already recorded as a manager change; this adds the one status change that
-- isn't: a line 'page_suspended' / 'page_restored' in company_audit_log, with who did it.
--
-- Additive only: one new function and one new trigger. Nothing existing is changed.
-- The checks run in the SAME transaction with a throw-away change: if any fails, nothing
-- changes. To go back later: rollback_add_company_suspend_audit.sql      Safe to re-run.
-- ============================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.company_page_status_audit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.page_status IS DISTINCT FROM OLD.page_status
     AND 'suspended' IN (NEW.page_status, OLD.page_status) THEN
    INSERT INTO company_audit_log (company_id, actor_id, action, details)
    VALUES (NEW.id, auth.uid(),
            CASE WHEN NEW.page_status = 'suspended' THEN 'page_suspended' ELSE 'page_restored' END,
            jsonb_build_object('from', OLD.page_status, 'to', NEW.page_status));
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.company_page_status_audit() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_company_page_status_audit ON public.companies;
CREATE TRIGGER trg_company_page_status_audit
  AFTER UPDATE OF page_status ON public.companies
  FOR EACH ROW EXECUTE FUNCTION public.company_page_status_audit();

-- ------------------------------------------------------------
-- Self-check: suspend and restore a page as a Duallin admin, then undo everything.
-- ------------------------------------------------------------
DO $$
DECLARE
  v_admin uuid := gen_random_uuid();   -- any id with the admin flag; the history has no foreign key
  v_page integer;
  v_status text;
  v_lines integer;
  v_other integer;
  v_problems text := '';
BEGIN
  SELECT id, page_status INTO v_page, v_status FROM companies WHERE page_status <> 'suspended' ORDER BY id LIMIT 1;
  IF v_page IS NULL THEN
    RAISE NOTICE 'self-check skipped: no page to try it on';
    RETURN;
  END IF;

  BEGIN
    PERFORM set_config('request.jwt.claims',
      json_build_object('sub', v_admin, 'role', 'authenticated', 'app_metadata', json_build_object('is_admin', true))::text, true);
    SET LOCAL ROLE authenticated;

    PERFORM public.admin_update_company(v_page, '{"page_status": "suspended"}'::jsonb);
    PERFORM public.admin_update_company(v_page, jsonb_build_object('page_status', v_status));
    -- an edit that doesn't touch the status writes no status line
    PERFORM public.admin_update_company(v_page, '{}'::jsonb);
    RESET ROLE;

    SELECT count(*) INTO v_lines FROM company_audit_log
    WHERE company_id = v_page AND actor_id = v_admin AND created_at = now()
      AND action IN ('page_suspended', 'page_restored');
    IF v_lines <> 2 THEN v_problems := v_problems || format(' expected 2 status lines, found %s;', v_lines); END IF;

    SELECT count(*) INTO v_other FROM company_audit_log
    WHERE company_id = v_page AND created_at = now() AND action = 'page_suspended'
      AND details = jsonb_build_object('from', v_status, 'to', 'suspended');
    IF v_other <> 1 THEN v_problems := v_problems || ' the suspend line does not say from/to;'; END IF;

    SELECT page_status INTO v_status FROM companies WHERE id = v_page;
    IF v_status = 'suspended' THEN v_problems := v_problems || ' the page stayed suspended;'; END IF;

    RAISE EXCEPTION 'undo the test' USING ERRCODE = 'P0002';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN
    NULL;   -- the test rows are gone; the function and trigger stay
  END;

  IF v_problems <> '' THEN
    RAISE EXCEPTION 'SELF-CHECK FAILED —%  NOTHING WAS CHANGED', v_problems;
  END IF;
  RAISE NOTICE 'self-check passed: suspending and restoring a page is recorded';
END;
$$;

COMMIT;
