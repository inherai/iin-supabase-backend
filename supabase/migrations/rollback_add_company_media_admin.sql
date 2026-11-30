-- ============================================================
-- UNDO add_company_media_admin_safe.sql.
--
-- Puts company_media_writable() back exactly as add_company_media_bucket_safe.sql created it:
-- only a page's owner / content manager may write. Files an admin already uploaded stay in place.
-- Before running the forward migration, compare the live definition with this one:
--     SELECT pg_get_functiondef('public.company_media_writable(text)'::regprocedure);
-- If they differ, rebuild this file from the live definition instead.
-- ============================================================
BEGIN;
CREATE OR REPLACE FUNCTION public.company_media_writable(p_name text)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public
AS $$
  -- exactly "<company id>/<file name>": no sub-folders, no "..", a plain file name
  SELECT CASE
    WHEN p_name ~ '^[0-9]{1,9}/[A-Za-z0-9_-][A-Za-z0-9._-]*$'
      THEN public.has_company_role(split_part(p_name, '/', 1)::integer, ARRAY['owner', 'content'])
    ELSE false
  END
$$;
COMMIT;
