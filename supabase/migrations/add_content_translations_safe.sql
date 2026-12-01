-- ============================================================
-- Translations of posts and comments (Hebrew ↔ English) — SELF-CHECKING (2026-11-29).
-- Run in the SQL Editor. Safe to re-run. To go back: rollback_add_content_translations.sql
--
-- content_translations: one row per (item, target language, version of its text). Written and
-- read only by POST /api/translate with the service role, after it checked that the member may
-- read the item. Members get no access at all: if they could insert, one could plant a fake
-- "translation" that every other reader would see.
--
-- content_hash is a hash of the item's text, so an edit misses the old row by itself. The triggers
-- below also delete a post's / comment's translations when it is edited or deleted, so text the
-- author removed doesn't live on in another language.
-- ============================================================
BEGIN;

CREATE TABLE IF NOT EXISTS public.content_translations (
  kind          text        NOT NULL CHECK (kind IN ('post', 'comment')),
  source_id     text        NOT NULL,          -- posts.id is text, comments.id bigint
  target_lang   text        NOT NULL CHECK (target_lang IN ('en', 'he')),
  content_hash  text        NOT NULL,
  source_lang   text        NOT NULL CHECK (source_lang IN ('en', 'he')),
  title         text,
  body          text        NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (kind, source_id, target_lang, content_hash)
);

CREATE INDEX IF NOT EXISTS idx_content_translations_hash
  ON public.content_translations (content_hash, target_lang);

ALTER TABLE public.content_translations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.content_translations FROM anon, authenticated;
GRANT ALL ON public.content_translations TO service_role;

CREATE OR REPLACE FUNCTION public.drop_content_translations()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- an update that didn't change the text keeps its translations
  -- (nested IFs: PL/pgSQL resolves every field of an expression up front, so NEW.subject must
  --  never appear in an expression that runs for comments — see fix_content_translations_trigger_safe.sql)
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

DROP TRIGGER IF EXISTS posts_drop_translations ON public.posts;
CREATE TRIGGER posts_drop_translations
  AFTER UPDATE OF subject, message OR DELETE ON public.posts
  FOR EACH ROW EXECUTE FUNCTION public.drop_content_translations();

DROP TRIGGER IF EXISTS comments_drop_translations ON public.comments;
CREATE TRIGGER comments_drop_translations
  AFTER UPDATE OF message OR DELETE ON public.comments
  FOR EACH ROW EXECUTE FUNCTION public.drop_content_translations();

-- ------------------------------------------------------------
-- Checks (no real post is touched: posts have other triggers). Any failure rolls back.
-- ------------------------------------------------------------
DO $$
BEGIN
  IF has_table_privilege('authenticated', 'public.content_translations', 'SELECT')
     OR has_table_privilege('authenticated', 'public.content_translations', 'INSERT')
     OR has_table_privilege('anon', 'public.content_translations', 'SELECT') THEN
    RAISE EXCEPTION 'members must have no access to content_translations';
  END IF;
  IF NOT has_table_privilege('service_role', 'public.content_translations', 'INSERT') THEN
    RAISE EXCEPTION 'service_role must be able to write content_translations';
  END IF;
  IF (SELECT count(*) FROM pg_trigger
       WHERE tgname IN ('posts_drop_translations', 'comments_drop_translations') AND NOT tgisinternal) <> 2 THEN
    RAISE EXCEPTION 'translation clean-up triggers missing';
  END IF;
  IF has_function_privilege('authenticated', 'public.drop_content_translations()', 'EXECUTE') THEN
    RAISE EXCEPTION 'members must not call drop_content_translations';
  END IF;
END;
$$;

COMMIT;
