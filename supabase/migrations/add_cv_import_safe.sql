-- ============================================================
-- CV import and "My resumes" — SELF-CHECKING (2026-12-21). Run in the SQL Editor.
--
-- 1. profile_imports: one row each time a member's CV is read, and again when she adds it to
--    her profile. Counts only — never the CV's content. Used for the daily limit (5 reads a day)
--    and to see how the importer is used.
-- 2. member_resumes: "My resumes" — up to 5 PDF files a member keeps for job applications,
--    one of them the default. Only she can see them: they are not on her profile and nobody can
--    search them. A company receives a COPY only when she attaches one to an application
--    (the job-resumes bucket); deleting a file here doesn't recall a copy already sent.
--    `parsed` keeps what was read from the file, so her profile can say what the file has that
--    the profile doesn't, without reading the file again.
-- 3. member-resumes: a PRIVATE storage bucket. Path: "<member id>/<file>.pdf", her folder only.
--
-- Everything runs in the member's own session (RLS); no service role is involved.
-- Additive only: two new tables, one bucket, their policies. Nothing existing is changed.
-- The checks run in the SAME transaction with throw-away rows: if any fails, nothing
-- changes. To go back later: rollback_add_cv_import.sql         Safe to re-run.
-- ============================================================
BEGIN;

-- ------------------------------------------------------------
-- 1. profile_imports
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.profile_imports (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id     uuid        NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE,
  stage       text        NOT NULL CHECK (stage IN ('read', 'applied')),
  source      text        CHECK (source IN ('text', 'images')),
  counts      jsonb       NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(counts) = 'object' AND pg_column_size(counts) < 2000),
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS profile_imports_user_time ON public.profile_imports (user_id, created_at DESC);

ALTER TABLE public.profile_imports ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.profile_imports FROM anon, authenticated;
GRANT SELECT ON public.profile_imports TO authenticated;
GRANT INSERT (stage, source, counts) ON public.profile_imports TO authenticated;
GRANT ALL ON public.profile_imports TO service_role;

DROP POLICY IF EXISTS "A member sees her own imports" ON public.profile_imports;
CREATE POLICY "A member sees her own imports" ON public.profile_imports
  FOR SELECT TO authenticated USING (user_id = auth.uid());
DROP POLICY IF EXISTS "A member records her own imports" ON public.profile_imports;
CREATE POLICY "A member records her own imports" ON public.profile_imports
  FOR INSERT TO authenticated WITH CHECK (user_id = auth.uid());

-- ------------------------------------------------------------
-- 2. member_resumes
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.member_resumes (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id       uuid        NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE,
  storage_path  text        NOT NULL UNIQUE,
  file_name     text        NOT NULL CHECK (char_length(file_name) BETWEEN 1 AND 200),
  size_bytes    integer     NOT NULL CHECK (size_bytes > 0 AND size_bytes <= 5242880),
  is_default    boolean     NOT NULL DEFAULT false,
  parsed        jsonb       CHECK (parsed IS NULL OR (jsonb_typeof(parsed) = 'object' AND pg_column_size(parsed) < 200000)),
  created_at    timestamptz NOT NULL DEFAULT now(),
  CHECK (split_part(storage_path, '/', 1) = user_id::text)
);
CREATE INDEX IF NOT EXISTS member_resumes_user ON public.member_resumes (user_id, created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS member_resumes_one_default ON public.member_resumes (user_id) WHERE is_default;

ALTER TABLE public.member_resumes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.member_resumes FROM anon, authenticated;
GRANT SELECT, DELETE ON public.member_resumes TO authenticated;
GRANT INSERT (storage_path, file_name, size_bytes, is_default, parsed) ON public.member_resumes TO authenticated;
GRANT UPDATE (file_name, is_default) ON public.member_resumes TO authenticated;
GRANT ALL ON public.member_resumes TO service_role;

DROP POLICY IF EXISTS "A member sees her own resumes" ON public.member_resumes;
CREATE POLICY "A member sees her own resumes" ON public.member_resumes
  FOR SELECT TO authenticated USING (user_id = auth.uid());
DROP POLICY IF EXISTS "A member adds her own resumes" ON public.member_resumes;
CREATE POLICY "A member adds her own resumes" ON public.member_resumes
  FOR INSERT TO authenticated WITH CHECK (user_id = auth.uid());
DROP POLICY IF EXISTS "A member renames her own resumes" ON public.member_resumes;
CREATE POLICY "A member renames her own resumes" ON public.member_resumes
  FOR UPDATE TO authenticated USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());
DROP POLICY IF EXISTS "A member deletes her own resumes" ON public.member_resumes;
CREATE POLICY "A member deletes her own resumes" ON public.member_resumes
  FOR DELETE TO authenticated USING (user_id = auth.uid());

-- At most 5 files; the first one is the default; a new default takes the mark from the old one.
CREATE OR REPLACE FUNCTION public.member_resumes_before_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM pg_advisory_xact_lock(hashtext('member_resumes:' || NEW.user_id::text));
    IF (SELECT count(*) FROM member_resumes WHERE user_id = NEW.user_id) >= 5 THEN
      RAISE EXCEPTION 'resume_limit' USING ERRCODE = 'P0001', HINT = 'A member keeps at most 5 resumes.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM member_resumes WHERE user_id = NEW.user_id) THEN
      NEW.is_default := true;
    END IF;
  END IF;
  IF NEW.is_default AND (TG_OP = 'INSERT' OR NOT OLD.is_default) THEN
    UPDATE member_resumes SET is_default = false WHERE user_id = NEW.user_id AND is_default AND id IS DISTINCT FROM NEW.id;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.member_resumes_before_write() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_member_resumes_before_write ON public.member_resumes;
CREATE TRIGGER trg_member_resumes_before_write
  BEFORE INSERT OR UPDATE OF is_default ON public.member_resumes
  FOR EACH ROW EXECUTE FUNCTION public.member_resumes_before_write();

-- When the default is deleted, the newest remaining file becomes the default.
CREATE OR REPLACE FUNCTION public.member_resumes_after_delete()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF OLD.is_default THEN
    UPDATE member_resumes SET is_default = true
    WHERE id = (SELECT id FROM member_resumes WHERE user_id = OLD.user_id ORDER BY created_at DESC, id DESC LIMIT 1);
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.member_resumes_after_delete() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_member_resumes_after_delete ON public.member_resumes;
CREATE TRIGGER trg_member_resumes_after_delete
  AFTER DELETE ON public.member_resumes
  FOR EACH ROW EXECUTE FUNCTION public.member_resumes_after_delete();

-- ------------------------------------------------------------
-- 3. The files: a PRIVATE bucket, her own folder only
-- ------------------------------------------------------------
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('member-resumes', 'member-resumes', false, 5242880, ARRAY['application/pdf'])
ON CONFLICT (id) DO UPDATE SET public = false, file_size_limit = 5242880, allowed_mime_types = ARRAY['application/pdf'];

CREATE OR REPLACE FUNCTION public.member_resume_path_ok(p_name text)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public
AS $$
  SELECT p_name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[A-Za-z0-9_-][A-Za-z0-9._-]*\.pdf$'
     AND split_part(p_name, '/', 1) = auth.uid()::text
$$;

DROP POLICY IF EXISTS "member resumes read own" ON storage.objects;
CREATE POLICY "member resumes read own" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'member-resumes' AND public.member_resume_path_ok(name));
DROP POLICY IF EXISTS "member resumes upload own" ON storage.objects;
CREATE POLICY "member resumes upload own" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'member-resumes' AND public.member_resume_path_ok(name));
DROP POLICY IF EXISTS "member resumes delete own" ON storage.objects;
CREATE POLICY "member resumes delete own" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'member-resumes' AND public.member_resume_path_ok(name));

-- ------------------------------------------------------------
-- Checks (test rows are undone; a failure undoes the whole migration)
-- ------------------------------------------------------------
DO $$
DECLARE
  v_a uuid; v_b uuid;
  v_n bigint; v_first bigint; v_last bigint; v_default bigint;
  v_problems text := '';
BEGIN
  SELECT id INTO v_a FROM auth.users ORDER BY created_at LIMIT 1;
  SELECT id INTO v_b FROM auth.users WHERE id <> v_a ORDER BY created_at LIMIT 1;
  IF v_b IS NULL THEN
    RAISE EXCEPTION 'NOTHING WAS CHANGED — the checks need two members';
  END IF;

  BEGIN
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;

    -- her own import rows
    INSERT INTO profile_imports (stage, source, counts) VALUES ('read', 'text', '{"experience": 3}');
    BEGIN
      INSERT INTO profile_imports (user_id, stage) VALUES (v_b, 'read');
      v_problems := v_problems || ' a member recorded an import for someone else;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;

    -- five files: the first is the default, a sixth is refused
    FOR i IN 1..5 LOOP
      INSERT INTO member_resumes (storage_path, file_name, size_bytes)
      VALUES (v_a::text || '/check-' || i || '.pdf', 'check ' || i || '.pdf', 1000)
      RETURNING id INTO v_last;
      IF i = 1 THEN v_first := v_last; END IF;
    END LOOP;
    SELECT id INTO v_default FROM member_resumes WHERE user_id = v_a AND is_default;
    IF v_default IS DISTINCT FROM v_first THEN v_problems := v_problems || ' the first file did not become the default;'; END IF;
    BEGIN
      INSERT INTO member_resumes (storage_path, file_name, size_bytes) VALUES (v_a::text || '/check-6.pdf', 'six.pdf', 1000);
      v_problems := v_problems || ' a sixth file was accepted;';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    -- a file in someone else's folder is refused
    DELETE FROM member_resumes WHERE id = v_last;
    BEGIN
      INSERT INTO member_resumes (storage_path, file_name, size_bytes) VALUES (v_b::text || '/check-x.pdf', 'x.pdf', 1000);
      v_problems := v_problems || ' a file was recorded in another member''s folder;';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    -- a new default takes the mark; deleting the default hands it to the newest file
    UPDATE member_resumes SET is_default = true WHERE id = v_last - 1;
    SELECT count(*) INTO v_n FROM member_resumes WHERE user_id = v_a AND is_default;
    IF v_n <> 1 THEN v_problems := v_problems || format(' %s defaults after changing it;', v_n); END IF;
    DELETE FROM member_resumes WHERE id = v_last - 1;
    SELECT count(*) INTO v_n FROM member_resumes WHERE user_id = v_a AND is_default;
    IF v_n <> 1 THEN v_problems := v_problems || ' no default after deleting the default;'; END IF;
    RESET ROLE;

    -- another member sees none of it and can change none of it
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_b, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO v_n FROM member_resumes WHERE user_id = v_a;
    IF v_n <> 0 THEN v_problems := v_problems || ' another member sees her resumes;'; END IF;
    SELECT count(*) INTO v_n FROM profile_imports WHERE user_id = v_a;
    IF v_n <> 0 THEN v_problems := v_problems || ' another member sees her imports;'; END IF;
    UPDATE member_resumes SET file_name = 'mine' WHERE user_id = v_a;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n <> 0 THEN v_problems := v_problems || ' another member renamed her resume;'; END IF;
    DELETE FROM member_resumes WHERE user_id = v_a;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n <> 0 THEN v_problems := v_problems || ' another member deleted her resume;'; END IF;
    IF public.member_resume_path_ok(v_a::text || '/check-1.pdf') THEN v_problems := v_problems || ' another member may open her folder;'; END IF;
    IF NOT public.member_resume_path_ok(v_b::text || '/cv-1.pdf') THEN v_problems := v_problems || ' a member may not use her own folder;'; END IF;
    IF public.member_resume_path_ok(v_b::text || '/../x.pdf') OR public.member_resume_path_ok(v_b::text || '/cv.docx') THEN
      v_problems := v_problems || ' an odd file path is accepted;';
    END IF;
    RESET ROLE;

    RAISE EXCEPTION 'undo the test' USING ERRCODE = 'P0002';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN
    NULL;   -- the test rows are gone; the tables, bucket and policies stay
  END;

  IF v_problems <> '' THEN
    RAISE EXCEPTION 'SELF-CHECK FAILED —%  NOTHING WAS CHANGED', v_problems;
  END IF;
  RAISE NOTICE 'self-check passed: imports are counted, resumes are private, at most 5, one default';
END;
$$;

COMMIT;
