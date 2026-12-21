-- ============================================================
-- Company pages: sponsored promotion — SELF-CHECKING (2026-11-22). Run in the SQL Editor.
-- Needs add_company_pages_core_safe.sql, add_entitlements_safe.sql, add_company_jobs_safe.sql,
-- add_company_notifications_safe.sql (platform_admin_ids) and add_company_voice_safe.sql
-- (notifications.actor_company_id / company_id).
--
-- The guiding rule: the community is small — never flood, never nag.
--
-- 1. promotions: a page asks Duallin to promote one of its own posts (in the feed) or one of
--    its own open jobs (at the top of the jobs board), to reach a number of members within
--    a period. Asked by the page's owner / content managers (posts) or owner / recruiters
--    (jobs); always starts 'pending'; only a Duallin admin approves, rejects, pauses or
--    resumes. The page's managers may end their own campaign. Nothing is charged.
-- 2. Who sees a campaign (promotion_slot — the one place that decides):
--      * each member sees a campaign ONCE. Only if the approved campaign allows a reminder
--        (reminder_after_days), she may see it one more time after that many days — unless
--        she clicked it in the meantime;
--      * a post she has already seen in her feed the usual way is not promoted to her;
--      * "hide" removes the campaign for her for good; "not from this page" removes every
--        campaign of the page;
--      * not to the page's own managers; not a community-only post to a recruiter;
--      * a job only if it fits the board filters she chose and she hasn't applied;
--      * only while the campaign is active, in its dates, under its reach goal, the page is
--        managed (not suspended) and its plan includes 'promotions.enabled';
--      * one switch turns all promotion off (promotion_settings), and one each for the feed
--        and the board. How often the feed shows one at all is the feed's job: at most one
--        sponsored post per visit, never at the top.
--    Both feeds (latest / for you) ask the same function and share one record per member and
--    campaign, so switching between them never shows a campaign again.
-- 3. promotion_views / promotion_hides are written only through promotion_seen /
--    promotion_clicked / promotion_hide (SECURITY DEFINER, for the signed-in member herself);
--    nobody reads them directly. A page's managers see totals only (promotion_stats), never who.
-- 4. Duallin admins are told about a new request (PROMOTION_NEW); the member who asked is
--    told about the decision (PROMOTION_APPROVED / PROMOTION_REJECTED). Requests and every
--    status change are written to company_audit_log.
--
-- The checks run in the SAME transaction with throw-away rows: if any fails, nothing
-- changes. To go back later: rollback_add_company_promotions.sql         Safe to re-run.
-- ============================================================
BEGIN;

-- ------------------------------------------------------------
-- 1. Settings: one row
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.promotion_settings (
  id            boolean     PRIMARY KEY DEFAULT true CHECK (id),
  enabled       boolean     NOT NULL DEFAULT true,    -- the one switch for all promotion
  feed_enabled  boolean     NOT NULL DEFAULT true,
  board_enabled boolean     NOT NULL DEFAULT true,
  feed_position integer     NOT NULL DEFAULT 5 CHECK (feed_position BETWEEN 4 AND 20),  -- never at the top
  updated_at    timestamptz NOT NULL DEFAULT now(),
  updated_by    uuid
);
INSERT INTO public.promotion_settings (id) VALUES (true) ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.promotion_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.promotion_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.promotion_settings TO authenticated;
GRANT UPDATE (enabled, feed_enabled, board_enabled, feed_position) ON public.promotion_settings TO authenticated;
GRANT ALL ON public.promotion_settings TO service_role;

DROP POLICY IF EXISTS "Members read the promotion settings" ON public.promotion_settings;
CREATE POLICY "Members read the promotion settings" ON public.promotion_settings
  FOR SELECT TO authenticated USING (true);
DROP POLICY IF EXISTS "Admins change the promotion settings" ON public.promotion_settings;
CREATE POLICY "Admins change the promotion settings" ON public.promotion_settings
  FOR UPDATE TO authenticated
  USING (public.is_platform_admin()) WITH CHECK (public.is_platform_admin());

CREATE OR REPLACE FUNCTION public.promotion_settings_stamp()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.updated_at := now();
  NEW.updated_by := auth.uid();
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS promotion_settings_stamp ON public.promotion_settings;
CREATE TRIGGER promotion_settings_stamp
  BEFORE UPDATE ON public.promotion_settings
  FOR EACH ROW EXECUTE FUNCTION public.promotion_settings_stamp();

-- ------------------------------------------------------------
-- 2. Campaigns
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.promotions (
  id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  company_id          integer     NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  target_type         text        NOT NULL CHECK (target_type IN ('post', 'job')),
  post_id             text        REFERENCES public.posts(id) ON DELETE CASCADE,
  job_id              bigint      REFERENCES public.open_position(id) ON DELETE CASCADE,
  status              text        NOT NULL DEFAULT 'pending'
                                  CHECK (status IN ('pending', 'active', 'paused', 'rejected', 'ended')),
  reach_goal          integer     NOT NULL CHECK (reach_goal BETWEEN 10 AND 5000),   -- how many members to reach
  starts_at           timestamptz NOT NULL DEFAULT now(),
  ends_at             timestamptz NOT NULL,
  reminder_after_days integer              CHECK (reminder_after_days IS NULL OR reminder_after_days BETWEEN 3 AND 60),
  note                text                 CHECK (note IS NULL OR char_length(note) <= 500),
  requested_by        uuid        REFERENCES auth.users(id) ON DELETE SET NULL,
  reviewed_by         uuid,
  reviewed_at         timestamptz,
  review_note         text                 CHECK (review_note IS NULL OR char_length(review_note) <= 1000),
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT promotions_one_target CHECK ((target_type = 'post') = (post_id IS NOT NULL)
                                     AND (target_type = 'job')  = (job_id  IS NOT NULL)),
  CONSTRAINT promotions_period CHECK (ends_at > starts_at AND ends_at <= starts_at + interval '61 days')
);
CREATE INDEX IF NOT EXISTS idx_promotions_company ON public.promotions (company_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_promotions_live ON public.promotions (target_type, status, ends_at);

ALTER TABLE public.promotions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.promotions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.promotions TO authenticated;
GRANT INSERT (company_id, target_type, post_id, job_id, reach_goal, starts_at, ends_at, reminder_after_days, note)
  ON public.promotions TO authenticated;
GRANT UPDATE (status, reach_goal, ends_at, reminder_after_days, review_note) ON public.promotions TO authenticated;
GRANT DELETE ON public.promotions TO authenticated;
GRANT ALL ON public.promotions TO service_role;

DROP POLICY IF EXISTS "A page's managers and Duallin admins see its campaigns" ON public.promotions;
CREATE POLICY "A page's managers and Duallin admins see its campaigns" ON public.promotions
  FOR SELECT TO authenticated
  USING (public.has_company_role(company_id) OR public.is_platform_admin());

DROP POLICY IF EXISTS "A page's managers ask for a campaign" ON public.promotions;
CREATE POLICY "A page's managers ask for a campaign" ON public.promotions
  FOR INSERT TO authenticated
  WITH CHECK (public.has_company_role(company_id, ARRAY['owner', 'content', 'recruiter']));

DROP POLICY IF EXISTS "A page's managers end, Duallin admins decide" ON public.promotions;
CREATE POLICY "A page's managers end, Duallin admins decide" ON public.promotions
  FOR UPDATE TO authenticated
  USING (public.has_company_role(company_id, ARRAY['owner', 'content', 'recruiter']) OR public.is_platform_admin())
  WITH CHECK (public.has_company_role(company_id, ARRAY['owner', 'content', 'recruiter']) OR public.is_platform_admin());

DROP POLICY IF EXISTS "Duallin admins delete campaigns" ON public.promotions;
CREATE POLICY "Duallin admins delete campaigns" ON public.promotions
  FOR DELETE TO authenticated USING (public.is_platform_admin());

-- The rules a request and a decision must follow. SECURITY DEFINER: it reads the target post /
-- job and the plan; the row-level rules above have already checked who is asking.
CREATE OR REPLACE FUNCTION public.promotions_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me uuid := auth.uid();
  v_admin boolean := public.is_platform_admin();
  v_roles text[];
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.status := 'pending';
    NEW.reviewed_by := NULL; NEW.reviewed_at := NULL; NEW.review_note := NULL;
    NEW.created_at := now(); NEW.updated_at := now();
    NEW.starts_at := greatest(coalesce(NEW.starts_at, now()), now() - interval '1 minute');
    IF v_me IS NULL THEN RETURN NEW; END IF;   -- sessions without a member are not limited
    NEW.requested_by := v_me;

    v_roles := CASE NEW.target_type WHEN 'post' THEN ARRAY['owner', 'content'] ELSE ARRAY['owner', 'recruiter'] END;
    IF NOT (public.has_company_role(NEW.company_id, v_roles) OR v_admin) THEN
      RAISE EXCEPTION 'not_a_manager' USING ERRCODE = '42501';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM companies WHERE id = NEW.company_id AND page_status = 'claimed') THEN
      RAISE EXCEPTION 'page_not_active' USING ERRCODE = '42501';
    END IF;
    IF NOT coalesce((SELECT e.enabled FROM public.entitlement_value('company', NEW.company_id::text, 'promotions.enabled') e), false) THEN
      RAISE EXCEPTION 'plan_does_not_include' USING ERRCODE = '42501';
    END IF;
    IF NEW.target_type = 'post' AND NOT EXISTS (SELECT 1 FROM posts WHERE id = NEW.post_id AND company_id = NEW.company_id) THEN
      RAISE EXCEPTION 'not_the_pages_post' USING ERRCODE = '42501';
    END IF;
    IF NEW.target_type = 'job' AND NOT EXISTS (SELECT 1 FROM open_position WHERE id = NEW.job_id AND company_id = NEW.company_id AND status = 'open') THEN
      RAISE EXCEPTION 'not_the_pages_job' USING ERRCODE = '42501';
    END IF;
    IF EXISTS (SELECT 1 FROM promotions p
               WHERE p.status IN ('pending', 'active', 'paused')
                 AND p.ends_at > now()
                 AND (p.post_id = NEW.post_id OR p.job_id = NEW.job_id)) THEN
      RAISE EXCEPTION 'already_promoted' USING ERRCODE = '23505';
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE: what was asked for never changes
  NEW.company_id := OLD.company_id; NEW.target_type := OLD.target_type;
  NEW.post_id := OLD.post_id; NEW.job_id := OLD.job_id; NEW.starts_at := OLD.starts_at;
  NEW.requested_by := OLD.requested_by; NEW.created_at := OLD.created_at; NEW.note := OLD.note;
  NEW.updated_at := now();
  IF v_me IS NULL THEN RETURN NEW; END IF;

  IF v_admin THEN
    IF NEW.status IS DISTINCT FROM OLD.status THEN
      IF NOT (
           (OLD.status = 'pending' AND NEW.status IN ('active', 'rejected', 'ended'))
        OR (OLD.status = 'active'  AND NEW.status IN ('paused', 'ended'))
        OR (OLD.status = 'paused'  AND NEW.status IN ('active', 'ended'))
      ) THEN
        RAISE EXCEPTION 'not_allowed: % to %', OLD.status, NEW.status USING ERRCODE = '42501';
      END IF;
      IF OLD.status = 'pending' THEN NEW.reviewed_by := v_me; NEW.reviewed_at := now(); END IF;
    END IF;
    RETURN NEW;
  END IF;

  -- a page's manager: may only end a campaign of her page that is still running or waiting
  v_roles := CASE OLD.target_type WHEN 'post' THEN ARRAY['owner', 'content'] ELSE ARRAY['owner', 'recruiter'] END;
  IF NOT public.has_company_role(OLD.company_id, v_roles)
     OR NEW.status IS DISTINCT FROM 'ended'
     OR OLD.status NOT IN ('pending', 'active', 'paused')
     OR (NEW.reach_goal, NEW.ends_at, NEW.reminder_after_days, NEW.review_note)
        IS DISTINCT FROM (OLD.reach_goal, OLD.ends_at, OLD.reminder_after_days, OLD.review_note) THEN
    RAISE EXCEPTION 'not_allowed' USING ERRCODE = '42501';
  END IF;
  NEW.reviewed_by := OLD.reviewed_by; NEW.reviewed_at := OLD.reviewed_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.promotions_guard() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS promotions_guard ON public.promotions;
CREATE TRIGGER promotions_guard
  BEFORE INSERT OR UPDATE ON public.promotions
  FOR EACH ROW EXECUTE FUNCTION public.promotions_guard();

-- Who is told, and the page's history. Never blocks the request or the decision itself.
CREATE OR REPLACE FUNCTION public.promotions_after_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_action text;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NULL; END IF;

  v_action := CASE
    WHEN TG_OP = 'INSERT' THEN 'promotion_requested'
    WHEN OLD.status = 'pending' AND NEW.status = 'active' THEN 'promotion_approved'
    WHEN OLD.status = 'paused'  AND NEW.status = 'active' THEN 'promotion_resumed'
    ELSE 'promotion_' || NEW.status
  END;
  INSERT INTO company_audit_log (company_id, actor_id, action, details)
  VALUES (NEW.company_id, auth.uid(), v_action,
          jsonb_strip_nulls(jsonb_build_object('promotion_id', NEW.id, 'target_type', NEW.target_type,
                                               'post_id', NEW.post_id, 'job_id', NEW.job_id)));

  BEGIN
    IF TG_OP = 'INSERT' THEN
      INSERT INTO notifications (user_id, actor_id, actor_company_id, target_id, type, count, is_read, company_id)
      SELECT a, NEW.requested_by, NEW.company_id, NEW.id::text, 'PROMOTION_NEW', 1, false, NEW.company_id
      FROM public.platform_admin_ids() a
      WHERE a IS DISTINCT FROM NEW.requested_by;
    ELSIF OLD.status = 'pending' AND NEW.status IN ('active', 'rejected') AND NEW.requested_by IS NOT NULL THEN
      INSERT INTO notifications (user_id, actor_id, target_id, type, count, is_read, company_id)
      VALUES (NEW.requested_by, NULL, NEW.id::text,
              CASE NEW.status WHEN 'active' THEN 'PROMOTION_APPROVED' ELSE 'PROMOTION_REJECTED' END,
              1, false, NEW.company_id);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'promotions_after_change: %', SQLERRM;
  END;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.promotions_after_change() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS promotions_after_change ON public.promotions;
CREATE TRIGGER promotions_after_change
  AFTER INSERT OR UPDATE ON public.promotions
  FOR EACH ROW EXECUTE FUNCTION public.promotions_after_change();

-- ------------------------------------------------------------
-- 3. What each member saw, clicked and hid — written only through the functions below
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.promotion_views (
  promotion_id  bigint      NOT NULL REFERENCES public.promotions(id) ON DELETE CASCADE,
  user_id       uuid        NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  views         smallint    NOT NULL DEFAULT 1 CHECK (views BETWEEN 1 AND 2),
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at  timestamptz NOT NULL DEFAULT now(),
  clicked_at    timestamptz,
  PRIMARY KEY (promotion_id, user_id)
);
CREATE INDEX IF NOT EXISTS idx_promotion_views_user ON public.promotion_views (user_id);

CREATE TABLE IF NOT EXISTS public.promotion_hides (
  user_id      uuid        NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  promotion_id bigint      NOT NULL REFERENCES public.promotions(id) ON DELETE CASCADE,
  company_id   integer     REFERENCES public.companies(id) ON DELETE CASCADE,   -- set = "nothing from this page"
  created_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, promotion_id)
);
CREATE INDEX IF NOT EXISTS idx_promotion_hides_page ON public.promotion_hides (user_id, company_id) WHERE company_id IS NOT NULL;

ALTER TABLE public.promotion_views ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.promotion_hides ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.promotion_views, public.promotion_hides FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.promotion_views, public.promotion_hides TO service_role;

-- The one place that decides what a member is shown. p_kind 'post' (the feed) or 'job' (the
-- board). p_exclude_post_ids: posts already on her screen. For the board: the filters she chose.
CREATE OR REPLACE FUNCTION public.promotion_slot(
  p_kind text,
  p_exclude_post_ids text[] DEFAULT NULL,
  p_category text DEFAULT NULL,
  p_regions text[] DEFAULT NULL,
  p_seniority text[] DEFAULT NULL)
RETURNS TABLE (promotion_id bigint, company_id integer, post_id text, job_id bigint)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p.id, p.company_id, p.post_id, p.job_id
  FROM promotions p
  JOIN companies c ON c.id = p.company_id AND c.page_status = 'claimed'
  JOIN promotion_settings s ON s.id
  LEFT JOIN promotion_views v ON v.promotion_id = p.id AND v.user_id = auth.uid()
  WHERE auth.uid() IS NOT NULL
    AND s.enabled
    AND CASE p_kind WHEN 'post' THEN s.feed_enabled WHEN 'job' THEN s.board_enabled ELSE false END
    AND p.target_type = p_kind
    AND p.status = 'active' AND p.starts_at <= now() AND p.ends_at > now()
    -- once; a second time only if the campaign allows a reminder, that long after, and she didn't click
    AND (v.user_id IS NULL
         OR (p.reminder_after_days IS NOT NULL AND v.views < 2 AND v.clicked_at IS NULL
             AND v.last_seen_at < now() - make_interval(days => p.reminder_after_days)))
    -- under the reach goal (a reminder reaches no one new, so it doesn't count against it)
    AND (v.user_id IS NOT NULL OR (SELECT count(*) FROM promotion_views r WHERE r.promotion_id = p.id) < p.reach_goal)
    AND NOT public.has_company_role(p.company_id)
    AND NOT EXISTS (SELECT 1 FROM promotion_hides h
                    WHERE h.user_id = auth.uid() AND (h.promotion_id = p.id OR h.company_id = p.company_id))
    AND coalesce((SELECT e.enabled FROM public.entitlement_value('company', p.company_id::text, 'promotions.enabled') e), false)
    AND CASE p.target_type
      WHEN 'post' THEN
            NOT (p.post_id = ANY (coalesce(p_exclude_post_ids, '{}'::text[])))
        AND EXISTS (SELECT 1 FROM posts po WHERE po.id = p.post_id
                    AND (po.community_members_only IS NOT TRUE
                         OR ((auth.jwt() -> 'app_metadata') ->> 'role') IS DISTINCT FROM 'recruiters'))
        -- already seen in her feed the usual way: not promoted to her (her own sponsored view
        -- also leaves an impression, which is why a reminder skips this test)
        AND (v.user_id IS NOT NULL
             OR NOT EXISTS (SELECT 1 FROM post_impressions pi WHERE pi.post_id = p.post_id AND pi.user_id = auth.uid()))
      WHEN 'job' THEN
            EXISTS (SELECT 1 FROM open_position j WHERE j.id = p.job_id AND j.status = 'open'
                    AND (p_category IS NULL OR p_category = ANY (j.categories::text[]))
                    AND (coalesce(cardinality(p_regions), 0) = 0 OR j.location_region = ANY (p_regions))
                    AND (coalesce(cardinality(p_seniority), 0) = 0 OR j.seniority_level = ANY (p_seniority)))
        AND NOT EXISTS (SELECT 1 FROM job_applications a WHERE a.job_id = p.job_id AND a.user_id = auth.uid() AND a.status = 'applied')
        AND NOT EXISTS (SELECT 1 FROM job_submissions js WHERE js.job_id = p.job_id AND js.user_id = auth.uid())
      ELSE false
    END
  ORDER BY random()
  LIMIT 1
$$;
REVOKE ALL ON FUNCTION public.promotion_slot(text, text[], text, text[], text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.promotion_slot(text, text[], text, text[], text[]) TO authenticated;

-- She saw it (on screen long enough). The first time counts her as reached; a second time
-- counts only as the allowed reminder. Anything else changes nothing.
CREATE OR REPLACE FUNCTION public.promotion_seen(p_promotion bigint)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me uuid := auth.uid();
  v_company integer;
  v_reminder integer;
BEGIN
  IF v_me IS NULL THEN RETURN; END IF;
  SELECT company_id, reminder_after_days INTO v_company, v_reminder
  FROM promotions WHERE id = p_promotion AND status = 'active';
  IF NOT FOUND OR public.has_company_role(v_company) THEN RETURN; END IF;

  INSERT INTO promotion_views AS pv (promotion_id, user_id)
  VALUES (p_promotion, v_me)
  ON CONFLICT (promotion_id, user_id) DO UPDATE
    SET views = pv.views + 1, last_seen_at = now()
    WHERE pv.views < 2 AND pv.clicked_at IS NULL AND v_reminder IS NOT NULL
      AND pv.last_seen_at < now() - make_interval(days => v_reminder);
END;
$$;
REVOKE ALL ON FUNCTION public.promotion_seen(bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.promotion_seen(bigint) TO authenticated;

-- She clicked it (opened, reacted, commented): never shown to her again.
CREATE OR REPLACE FUNCTION public.promotion_clicked(p_promotion bigint)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me uuid := auth.uid();
  v_company integer;
BEGIN
  IF v_me IS NULL THEN RETURN; END IF;
  SELECT company_id INTO v_company FROM promotions WHERE id = p_promotion AND status IN ('active', 'paused', 'ended');
  IF NOT FOUND OR public.has_company_role(v_company) THEN RETURN; END IF;
  INSERT INTO promotion_views AS pv (promotion_id, user_id, clicked_at)
  VALUES (p_promotion, v_me, now())
  ON CONFLICT (promotion_id, user_id) DO UPDATE SET clicked_at = coalesce(pv.clicked_at, now());
END;
$$;
REVOKE ALL ON FUNCTION public.promotion_clicked(bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.promotion_clicked(bigint) TO authenticated;

-- "Hide": this campaign for good; with p_whole_page, every campaign of the page.
CREATE OR REPLACE FUNCTION public.promotion_hide(p_promotion bigint, p_whole_page boolean DEFAULT false)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me uuid := auth.uid();
  v_company integer;
BEGIN
  IF v_me IS NULL THEN RETURN; END IF;
  SELECT company_id INTO v_company FROM promotions WHERE id = p_promotion;
  IF NOT FOUND THEN RETURN; END IF;
  INSERT INTO promotion_hides AS ph (user_id, promotion_id, company_id)
  VALUES (v_me, p_promotion, CASE WHEN p_whole_page THEN v_company END)
  ON CONFLICT (user_id, promotion_id) DO UPDATE SET company_id = coalesce(ph.company_id, EXCLUDED.company_id);
END;
$$;
REVOKE ALL ON FUNCTION public.promotion_hide(bigint, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.promotion_hide(bigint, boolean) TO authenticated;

-- Totals per campaign — for the page's managers (their page) and Duallin admins (any page, or
-- all with p_company NULL). Never who.
CREATE OR REPLACE FUNCTION public.promotion_stats(p_company integer DEFAULT NULL)
RETURNS TABLE (promotion_id bigint, reached bigint, views bigint, clicks bigint, hides bigint, page_hides bigint)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT (public.is_platform_admin() OR (p_company IS NOT NULL AND public.has_company_role(p_company))) THEN
    RAISE EXCEPTION 'not_allowed' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT p.id,
         (SELECT count(*) FROM promotion_views v WHERE v.promotion_id = p.id),
         (SELECT coalesce(sum(v.views), 0)::bigint FROM promotion_views v WHERE v.promotion_id = p.id),
         (SELECT count(*) FROM promotion_views v WHERE v.promotion_id = p.id AND v.clicked_at IS NOT NULL),
         (SELECT count(*) FROM promotion_hides h WHERE h.promotion_id = p.id),
         (SELECT count(*) FROM promotion_hides h WHERE h.promotion_id = p.id AND h.company_id IS NOT NULL)
  FROM promotions p
  WHERE p_company IS NULL OR p.company_id = p_company;
END;
$$;
REVOKE ALL ON FUNCTION public.promotion_stats(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.promotion_stats(integer) TO authenticated;

-- ------------------------------------------------------------
-- 4. Self-check (all test rows are undone; a failure undoes the whole migration)
-- ------------------------------------------------------------
DO $$
DECLARE
  v_problems text := '';
  v_owner uuid; v_owner_email text; v_a uuid; v_b uuid; v_c uuid;
  v_admin uuid := gen_random_uuid();   -- any id with the admin flag
  v_page integer; v_other_page integer;
  v_post text := 'promo-selfcheck-' || floor(random() * 1e9)::bigint;
  v_job bigint;
  v_promo bigint; v_job_promo bigint;
  v_got bigint; v_n bigint; v_ok boolean;
  v_admins integer := (SELECT count(*) FROM public.platform_admin_ids());
BEGIN
  SELECT u.uuid, u.email INTO v_owner, v_owner_email FROM users u JOIN auth.users a ON a.id = u.uuid ORDER BY u.created_at LIMIT 1;
  SELECT u.uuid INTO v_a FROM users u JOIN auth.users a ON a.id = u.uuid WHERE u.uuid <> v_owner ORDER BY u.created_at LIMIT 1;
  SELECT u.uuid INTO v_b FROM users u JOIN auth.users a ON a.id = u.uuid WHERE u.uuid NOT IN (v_owner, v_a) ORDER BY u.created_at LIMIT 1;
  SELECT u.uuid INTO v_c FROM users u JOIN auth.users a ON a.id = u.uuid WHERE u.uuid NOT IN (v_owner, v_a, v_b) ORDER BY u.created_at LIMIT 1;
  IF v_c IS NULL THEN
    RAISE NOTICE 'self-check skipped: needs four members';
    RETURN;
  END IF;

  BEGIN
    -- a throw-away managed page with a post and an open job
    INSERT INTO companies (name, active) VALUES ('Promotion self-check ' || v_post, true) RETURNING id INTO v_page;
    INSERT INTO companies (name, active) VALUES ('Promotion self-check other ' || v_post, true) RETURNING id INTO v_other_page;
    INSERT INTO company_admins (company_id, user_id, role) VALUES (v_page, v_owner, 'owner'), (v_other_page, v_owner, 'owner');
    INSERT INTO posts (id, sender, message, sent_at, post_type, company_id, posted_by_uuid)
    VALUES (v_post, v_owner_email, 'self-check post', now(), 'post', v_page, v_owner);
    INSERT INTO open_position (job_id, job_title, company_id, company_name, source, location, categories, location_region,
                               time_posted, job_description, original_source_json, job_description_html)
    VALUES ('97' || floor(random() * 1e12)::bigint, 'Self-check engineer', v_page, 'Promotion self-check', 'Duallin', 'Tel Aviv',
            '{Development}', 'center', to_char(now(), 'FMDD/FMMM/YYYY'), 'x', '{}'::jsonb, '<p>x</p>')
    RETURNING id INTO v_job;
    UPDATE promotion_settings SET enabled = true, feed_enabled = true, board_enabled = true;

    -- 1. a member who doesn't manage the page can't ask
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    BEGIN
      INSERT INTO promotions (company_id, target_type, post_id, reach_goal, ends_at) VALUES (v_page, 'post', v_post, 100, now() + interval '14 days');
      v_problems := v_problems || ' a non-manager asked for a campaign;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    RESET ROLE;

    -- 2. the owner asks: it waits for Duallin, whatever status she sends; admins are told
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    INSERT INTO promotions (company_id, target_type, post_id, reach_goal, ends_at, reminder_after_days)
    VALUES (v_page, 'post', v_post, 100, now() + interval '14 days', 7) RETURNING id INTO v_promo;
    BEGIN
      UPDATE promotions SET status = 'active' WHERE id = v_promo;
      v_problems := v_problems || ' a manager approved her own campaign;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
      INSERT INTO promotions (company_id, target_type, post_id, reach_goal, ends_at) VALUES (v_page, 'post', v_post, 100, now() + interval '14 days');
      v_problems := v_problems || ' the same post was promoted twice at once;';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    BEGIN
      INSERT INTO promotions (company_id, target_type, post_id, reach_goal, ends_at) VALUES (v_other_page, 'post', v_post, 100, now() + interval '14 days');
      v_problems := v_problems || ' a page promoted another page''s post;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    RESET ROLE;
    SELECT status INTO STRICT v_ok FROM (SELECT status = 'pending' AS status FROM promotions WHERE id = v_promo) x;
    IF NOT v_ok THEN v_problems := v_problems || ' a new campaign was not pending;'; END IF;
    SELECT count(*) INTO v_n FROM notifications WHERE type = 'PROMOTION_NEW' AND target_id = v_promo::text;
    IF v_n <> v_admins - (CASE WHEN v_owner IN (SELECT public.platform_admin_ids()) THEN 1 ELSE 0 END) THEN
      v_problems := v_problems || format(' %s admins told about the request, expected %s;', v_n, v_admins);
    END IF;

    -- 3. nothing is shown before approval
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT promotion_id INTO v_got FROM public.promotion_slot('post');
    RESET ROLE;
    IF v_got IS NOT NULL THEN v_problems := v_problems || ' a pending campaign was shown;'; END IF;

    -- 4. a Duallin admin approves; the owner is told
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin, 'role', 'authenticated', 'app_metadata', json_build_object('is_admin', true))::text, true);
    SET LOCAL ROLE authenticated;
    UPDATE promotions SET status = 'active' WHERE id = v_promo;
    RESET ROLE;
    IF NOT EXISTS (SELECT 1 FROM notifications WHERE user_id = v_owner AND type = 'PROMOTION_APPROVED' AND target_id = v_promo::text) THEN
      v_problems := v_problems || ' the owner was not told about the approval;';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM company_audit_log WHERE company_id = v_page AND action = 'promotion_approved') THEN
      v_problems := v_problems || ' the approval is not in the page history;';
    END IF;

    -- 5. member A gets it once; the owner never
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('post');
    RESET ROLE;
    IF v_got = v_promo THEN v_problems := v_problems || ' the page''s own manager was shown its campaign;'; END IF;

    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('post');
    IF v_got IS DISTINCT FROM v_promo THEN v_problems := v_problems || ' an approved campaign was not shown;'; END IF;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('post', ARRAY[v_post]);
    IF v_got = v_promo THEN v_problems := v_problems || ' a post already on her screen was shown again;'; END IF;
    PERFORM public.promotion_seen(v_promo);
    PERFORM public.promotion_seen(v_promo);   -- seen again the same day: changes nothing
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('post');
    IF v_got = v_promo THEN v_problems := v_problems || ' a seen campaign was shown again;'; END IF;
    BEGIN
      PERFORM 1 FROM promotion_views LIMIT 1;
      v_problems := v_problems || ' a member read who saw campaigns;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    RESET ROLE;
    IF (SELECT views FROM promotion_views WHERE promotion_id = v_promo AND user_id = v_a) <> 1 THEN
      v_problems := v_problems || ' seeing it twice in a day counted twice;';
    END IF;

    -- 6. the reminder: after the allowed days, once more — and then never
    PERFORM set_config('request.jwt.claims', '', true);
    UPDATE promotion_views SET last_seen_at = now() - interval '8 days' WHERE promotion_id = v_promo AND user_id = v_a;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('post');
    IF v_got IS DISTINCT FROM v_promo THEN v_problems := v_problems || ' the allowed reminder was not shown;'; END IF;
    PERFORM public.promotion_seen(v_promo);
    RESET ROLE;
    PERFORM set_config('request.jwt.claims', '', true);
    UPDATE promotion_views SET last_seen_at = now() - interval '30 days' WHERE promotion_id = v_promo AND user_id = v_a;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('post');
    RESET ROLE;
    IF v_got = v_promo THEN v_problems := v_problems || ' a campaign was shown a third time;'; END IF;

    -- 7. member B already saw the post in her feed: not promoted to her
    PERFORM set_config('request.jwt.claims', '', true);
    INSERT INTO post_impressions (post_id, user_id) VALUES (v_post, v_b);
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_b, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('post');
    RESET ROLE;
    IF v_got = v_promo THEN v_problems := v_problems || ' a post she already saw was promoted to her;'; END IF;

    -- 8. member C hides "everything from this page"; the switch turns everything off
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_c, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('post');
    IF v_got IS DISTINCT FROM v_promo THEN v_problems := v_problems || ' a fresh member was not shown the campaign;'; END IF;
    PERFORM public.promotion_hide(v_promo, true);
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('post');
    IF v_got = v_promo THEN v_problems := v_problems || ' a hidden page was shown;'; END IF;
    RESET ROLE;

    -- 9. a job: shown on the board when it fits her filters, not after she applied
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    INSERT INTO promotions (company_id, target_type, job_id, reach_goal, ends_at)
    VALUES (v_page, 'job', v_job, 50, now() + interval '7 days') RETURNING id INTO v_job_promo;
    RESET ROLE;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin, 'role', 'authenticated', 'app_metadata', json_build_object('is_admin', true))::text, true);
    SET LOCAL ROLE authenticated;
    UPDATE promotions SET status = 'active' WHERE id = v_job_promo;
    RESET ROLE;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_b, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('job', NULL, 'Development', ARRAY['center']);
    IF v_got IS DISTINCT FROM v_job_promo THEN v_problems := v_problems || ' a fitting promoted job was not shown;'; END IF;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('job', NULL, 'QA');
    IF v_got = v_job_promo THEN v_problems := v_problems || ' a promoted job was shown outside her filters;'; END IF;
    RESET ROLE;
    PERFORM set_config('request.jwt.claims', '', true);
    INSERT INTO job_applications (user_id, job_id, status, applied_at) VALUES (v_b, v_job, 'applied', now());
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_b, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('job');
    RESET ROLE;
    IF v_got = v_job_promo THEN v_problems := v_problems || ' a job she applied to was promoted to her;'; END IF;

    -- 10. the switch, a suspended page, the reach goal
    PERFORM set_config('request.jwt.claims', '', true);
    UPDATE promotion_settings SET enabled = false;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_c, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('job');
    RESET ROLE;
    IF v_got IS NOT NULL THEN v_problems := v_problems || ' the off switch did not stop promotion;'; END IF;
    PERFORM set_config('request.jwt.claims', '', true);
    UPDATE promotion_settings SET enabled = true;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin, 'role', 'authenticated', 'app_metadata', json_build_object('is_admin', true))::text, true);
    PERFORM public.admin_update_company(v_page, '{"page_status": "suspended"}'::jsonb);
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_c, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('job');
    RESET ROLE;
    IF v_got IS NOT NULL THEN v_problems := v_problems || ' a suspended page was promoted;'; END IF;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin, 'role', 'authenticated', 'app_metadata', json_build_object('is_admin', true))::text, true);
    PERFORM public.admin_update_company(v_page, '{"page_status": "claimed"}'::jsonb);
    PERFORM set_config('request.jwt.claims', '', true);
    UPDATE promotions SET reach_goal = 10 WHERE id = v_job_promo;
    INSERT INTO promotion_views (promotion_id, user_id)
    SELECT v_job_promo, u.uuid FROM users u JOIN auth.users a ON a.id = u.uuid WHERE u.uuid NOT IN (v_owner, v_c) LIMIT 10;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_c, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_got := NULL; SELECT promotion_id INTO v_got FROM public.promotion_slot('job');
    RESET ROLE;
    IF v_got = v_job_promo THEN v_problems := v_problems || ' a campaign past its reach goal was shown;'; END IF;

    -- 11. totals for the page's managers only; the manager may end, not resume
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT reached INTO v_n FROM public.promotion_stats(v_page) WHERE promotion_id = v_promo;
    IF v_n <> 1 THEN v_problems := v_problems || format(' the page saw %s reached, expected 1;', v_n); END IF;
    UPDATE promotions SET status = 'ended' WHERE id = v_promo;
    RESET ROLE;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    BEGIN
      PERFORM 1 FROM public.promotion_stats(v_page);
      v_problems := v_problems || ' a member read another page''s campaign totals;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    SELECT count(*) INTO v_n FROM promotions;
    IF v_n > 0 THEN v_problems := v_problems || ' a member read the campaigns;'; END IF;
    RESET ROLE;
    IF (SELECT status FROM promotions WHERE id = v_promo) <> 'ended' THEN v_problems := v_problems || ' the manager could not end her campaign;'; END IF;

    RAISE EXCEPTION 'undo the test' USING ERRCODE = 'P0002';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN
    NULL;   -- the test rows are gone; the tables and functions stay
  END;

  IF v_problems <> '' THEN
    RAISE EXCEPTION 'SELF-CHECK FAILED —%  NOTHING WAS CHANGED', v_problems;
  END IF;
  RAISE NOTICE 'self-check passed: promotion asks, decides, shows once (and a reminder), respects hides, filters, the switch and the goal';
END;
$$;

COMMIT;
