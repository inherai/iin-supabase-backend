-- Rollback of add_cv_import_safe.sql: removes the two tables, the bucket's policies and functions.
-- The files members saved stay in the member-resumes bucket until it is emptied from the
-- dashboard (Storage → member-resumes), because storage objects can't be deleted from SQL.
BEGIN;
DROP POLICY IF EXISTS "member resumes read own" ON storage.objects;
DROP POLICY IF EXISTS "member resumes upload own" ON storage.objects;
DROP POLICY IF EXISTS "member resumes delete own" ON storage.objects;
DROP FUNCTION IF EXISTS public.member_resume_path_ok(text);
DROP TABLE IF EXISTS public.member_resumes;
DROP FUNCTION IF EXISTS public.member_resumes_before_write();
DROP FUNCTION IF EXISTS public.member_resumes_after_delete();
DROP TABLE IF EXISTS public.profile_imports;
COMMIT;
