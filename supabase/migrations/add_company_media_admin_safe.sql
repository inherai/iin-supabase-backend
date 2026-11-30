-- ============================================================
-- Let a Duallin admin upload a page's logo / cover — SELF-CHECKING (2026-11-30). Run in the SQL Editor.
-- Needs add_company_media_bucket_safe.sql (company_media_writable) and
-- add_company_pages_core_safe.sql (is_platform_admin).
--
-- The API already lets an admin edit any page, but the image itself goes straight to storage,
-- where only the page's owner / content manager could write — so an admin got
-- "new row violates row-level security policy". Now a Duallin admin may write too.
-- The path rule is unchanged: exactly "<company id>/<file name>", for admins as well.
-- has_company_role() is NOT touched (many other rules use it).
--
-- The check runs in the SAME transaction: if it fails, nothing changes.
-- To go back later: rollback_add_company_media_admin.sql        Safe to re-run.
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
      THEN public.is_platform_admin()
        OR public.has_company_role(split_part(p_name, '/', 1)::integer, ARRAY['owner', 'content'])
    ELSE false
  END
$$;

DO $$
DECLARE
  v_problems text := '';
  v_owner uuid; v_company integer; v_member uuid; v_ok boolean;
BEGIN
  SELECT user_id, company_id INTO v_owner, v_company FROM public.company_admins WHERE role = 'owner' ORDER BY created_at LIMIT 1;
  SELECT uuid INTO v_member FROM public.users u WHERE status = 'Active' AND NOT EXISTS (SELECT 1 FROM public.company_admins a WHERE a.user_id = u.uuid) ORDER BY uuid LIMIT 1;

  -- an admin who manages no page: any page's folder, still only plain "<id>/<file>" paths
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_member, 'role', 'authenticated', 'app_metadata', json_build_object('is_admin', true))::text, true);
  SET LOCAL ROLE authenticated;
  SELECT public.company_media_writable(coalesce(v_company, 1) || '/logo-1.webp') INTO v_ok;
  IF v_ok IS NOT TRUE THEN v_problems := v_problems || ' an admin may not write to a page''s folder;'; END IF;
  SELECT public.company_media_writable('logo.webp') OR public.company_media_writable('x/1/logo.webp')
      OR public.company_media_writable('1/') OR public.company_media_writable('1/../2/logo.webp')
      OR public.company_media_writable('1/sub/logo.webp') OR public.company_media_writable('1/..') INTO v_ok;
  IF v_ok IS NOT FALSE THEN v_problems := v_problems || ' an admin may write outside a page folder;'; END IF;
  RESET ROLE;

  -- an owner: unchanged — her page only
  IF v_owner IS NOT NULL THEN
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT public.company_media_writable(v_company || '/logo-1.webp') INTO v_ok;
    IF v_ok IS NOT TRUE THEN v_problems := v_problems || ' an owner may not write to her page''s folder;'; END IF;
    SELECT public.company_media_writable((v_company + 1) || '/logo-1.webp') INTO v_ok;
    IF v_ok IS NOT FALSE THEN v_problems := v_problems || ' an owner may write to another page''s folder;'; END IF;
    RESET ROLE;
  END IF;

  -- an ordinary member, and a member whose app_metadata says is_admin false: still nothing
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_member, 'role', 'authenticated')::text, true);
  SET LOCAL ROLE authenticated;
  SELECT public.company_media_writable(coalesce(v_company, 1) || '/logo-1.webp') INTO v_ok;
  IF v_ok IS NOT FALSE THEN v_problems := v_problems || ' an ordinary member may write to a page''s folder;'; END IF;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_member, 'role', 'authenticated', 'app_metadata', json_build_object('is_admin', false))::text, true);
  SET LOCAL ROLE authenticated;
  SELECT public.company_media_writable(coalesce(v_company, 1) || '/logo-1.webp') INTO v_ok;
  IF v_ok IS NOT FALSE THEN v_problems := v_problems || ' is_admin=false is treated as an admin;'; END IF;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '', true);

  IF (SELECT count(*) FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname LIKE 'company media %') <> 4 THEN
    v_problems := v_problems || ' the storage rules are not all in place;';
  END IF;

  IF v_problems <> '' THEN
    RAISE EXCEPTION 'NOTHING WAS CHANGED — a check failed:%', v_problems;
  END IF;
  RAISE NOTICE 'All checks passed: a Duallin admin may now upload page logos / covers; members unchanged.';
END $$;

COMMIT;
