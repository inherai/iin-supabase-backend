-- ============================================================
-- Fix: editing or deleting a comment failed — SELF-CHECKING (2026-11-30). Run in the SQL Editor.
-- Fixes add_content_translations_safe.sql (2026-11-29).
--
-- drop_content_translations() is shared by posts and comments. Its first IF was one expression:
--   TG_OP = 'UPDATE' AND TG_TABLE_NAME = 'posts' AND ... AND NEW.subject IS NOT DISTINCT FROM OLD.subject
-- PL/pgSQL resolves every field in an expression before it evaluates any of it, so on a comment
-- (no "subject" column) the trigger raised 42703 'record "new" has no field "subject"' and the
-- whole UPDATE / DELETE was refused: no comment could be edited or deleted, and a post with
-- comments could not be deleted (its comments go with it, ON DELETE CASCADE).
-- Now each table's fields are read only inside that table's own IF.
--
-- The checks run on two temporary tables named posts / comments (same trigger, same function),
-- so no real post or comment is touched. If a check fails, nothing changes.   Safe to re-run.
-- ============================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.drop_content_translations()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- an update that didn't change the text keeps its translations
  -- (nested IFs: a table's fields are read only for that table)
  IF TG_OP = 'UPDATE' THEN
    IF TG_TABLE_NAME = 'posts' THEN
      IF NEW.message IS NOT DISTINCT FROM OLD.message AND NEW.subject IS NOT DISTINCT FROM OLD.subject THEN
        RETURN NEW;
      END IF;
    ELSIF NEW.message IS NOT DISTINCT FROM OLD.message THEN
      RETURN NEW;
    END IF;
  END IF;
  DELETE FROM public.content_translations
   WHERE kind = CASE TG_TABLE_NAME WHEN 'posts' THEN 'post' ELSE 'comment' END
     AND source_id = OLD.id::text;
  RETURN COALESCE(NEW, OLD);
END;
$$;
REVOKE ALL ON FUNCTION public.drop_content_translations() FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------
-- Checks. Any failure rolls everything back.
-- ------------------------------------------------------------
CREATE TEMP TABLE posts    (id text PRIMARY KEY, subject text, message text) ON COMMIT DROP;
CREATE TEMP TABLE comments (id bigint PRIMARY KEY, message text) ON COMMIT DROP;
CREATE TRIGGER t_drop AFTER UPDATE OF subject, message OR DELETE ON pg_temp.posts
  FOR EACH ROW EXECUTE FUNCTION public.drop_content_translations();
CREATE TRIGGER t_drop AFTER UPDATE OF message OR DELETE ON pg_temp.comments
  FOR EACH ROW EXECUTE FUNCTION public.drop_content_translations();

DO $$
BEGIN
  INSERT INTO pg_temp.posts VALUES ('check-post', 's', 'm');
  INSERT INTO pg_temp.comments VALUES (-1, 'm');

  -- the cases that failed: a comment edited (same text and new text) and deleted
  UPDATE pg_temp.comments SET message = 'm' WHERE id = -1;
  UPDATE pg_temp.comments SET message = 'edited' WHERE id = -1;
  DELETE FROM pg_temp.comments WHERE id = -1;

  -- posts still work as before
  UPDATE pg_temp.posts SET subject = 's', message = 'm' WHERE id = 'check-post';
  UPDATE pg_temp.posts SET subject = 'edited' WHERE id = 'check-post';
  DELETE FROM pg_temp.posts WHERE id = 'check-post';

  -- the real triggers still point at the function
  IF (SELECT count(*) FROM pg_trigger
       WHERE tgfoid = 'public.drop_content_translations()'::regprocedure
         AND tgrelid IN ('public.posts'::regclass, 'public.comments'::regclass)) <> 2 THEN
    RAISE EXCEPTION 'NOTHING WAS CHANGED — the translation clean-up triggers on posts / comments are missing';
  END IF;
  IF has_function_privilege('authenticated', 'public.drop_content_translations()', 'EXECUTE') THEN
    RAISE EXCEPTION 'NOTHING WAS CHANGED — members must not call drop_content_translations';
  END IF;
  RAISE NOTICE 'All checks passed: comments can be edited and deleted again; posts unchanged.';
END $$;

COMMIT;
