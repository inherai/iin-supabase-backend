-- Rollback of add_content_translations_safe.sql: removes the cached translations and the triggers.
BEGIN;
DROP TRIGGER IF EXISTS posts_drop_translations ON public.posts;
DROP TRIGGER IF EXISTS comments_drop_translations ON public.comments;
DROP FUNCTION IF EXISTS public.drop_content_translations();
DROP TABLE IF EXISTS public.content_translations;
COMMIT;
