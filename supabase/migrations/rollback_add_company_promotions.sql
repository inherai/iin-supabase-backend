-- Rollback of add_company_promotions_safe.sql: removes everything it added.
-- This DELETES the campaigns and their view / hide records. The page-history lines and the
-- notifications it wrote stay (they are rows in existing tables).
BEGIN;
DROP FUNCTION IF EXISTS public.promotion_stats(integer);
DROP FUNCTION IF EXISTS public.promotion_hide(bigint, boolean);
DROP FUNCTION IF EXISTS public.promotion_clicked(bigint);
DROP FUNCTION IF EXISTS public.promotion_seen(bigint);
DROP FUNCTION IF EXISTS public.promotion_slot(text, text[], text, text[], text[]);
DROP TABLE IF EXISTS public.promotion_hides;
DROP TABLE IF EXISTS public.promotion_views;
DROP TABLE IF EXISTS public.promotions;          -- its triggers go with it
DROP FUNCTION IF EXISTS public.promotions_after_change();
DROP FUNCTION IF EXISTS public.promotions_guard();
DROP TABLE IF EXISTS public.promotion_settings;
DROP FUNCTION IF EXISTS public.promotion_settings_stamp();
COMMIT;
