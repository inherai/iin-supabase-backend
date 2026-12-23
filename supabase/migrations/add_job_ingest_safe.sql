-- ============================================================
-- Job ingestion from an outside collecting agent — SELF-CHECKING (2026-12-23). Run in the SQL Editor.
-- Needs add_company_jobs_safe.sql (status column + open_position_guard).
--
-- What it adds
--   1. Five more job categories: DevOps, Cyber, IT, Hardware, UX/UI.
--   2. Two more job statuses, used only by ingested jobs:
--        pending — waiting for a Duallin admin to approve it (not on the board)
--        stale   — its board wasn't confirmed for 7 days (off the board until it is seen again)
--   3. Ingestion columns on open_position (all nullable; existing rows untouched).
--   4. job_ingest_sources: one row per agent — the SHA-256 of its token (never the token
--      itself), and whether its jobs are published without review (off by default).
--   4b. job_ingest_full_boards: the boards whose employer agreed to have its job texts shown.
--   4d. Region (2026-12-24): an ingested job gets the board's region filter value
--      (location_region) from the place the agent wrote — about 100 tech locations, Hebrew and
--      English; a remote job is nationwide; an unknown place stays without a region.
--   4c. Intake sessions (2026-12-24): an agent that can't keep a key (e.g. ChatGPT's Dot) signs
--      in once on duallin.com/job-intake with its source's intake password and gets a session
--      token kept in its browser. The session can only send jobs for that source — it is not a
--      duallin account and reads nothing. Unused for 30 days it expires; it can be revoked.
--   5. ingest_jobs(token, request): the only way an agent writes. It checks the token, every
--      field, and builds the shown description HERE (escaped) — no HTML from outside is ever
--      stored. Two modes per job:
--        facts (default) — no text from the source at all: the description is built here from
--          the job's facts (type, experience, skills, deadline…) plus a link to the original.
--          Any text the agent sends anyway is discarded, also from the stored raw item.
--        full — only for a board in job_ingest_full_boards (otherwise saved as facts): the
--          agent's rewritten text, or, without it, process-job-ai enriches it as before.
--      Closing is per board: only a board the agent says it scanned completely closes its
--      unseen jobs, and only if at least one of its jobs was seen in that run.
--   6. job_ingest_reviews + review_ingested_job(): an admin approves or rejects a pending job.
--      Kept outside open_position, so open_position_guard stays exactly as it is.
--
-- What it does NOT change: how existing jobs are read, written, imported or shown; the guard;
-- the AI step; company pages. Jobs for a page a company manages are skipped (the guard does it).
--
-- The checks run in the SAME transaction with throw-away test rows: if any fails, nothing
-- changes. To go back later: rollback_add_job_ingest.sql                    Safe to re-run.
-- ============================================================
BEGIN;

-- ------------------------------------------------------------
-- 1. Categories (an enum value can be used only after this transaction commits — nothing
--    below uses the new ones)
-- ------------------------------------------------------------
ALTER TYPE public.job_category ADD VALUE IF NOT EXISTS 'DevOps';
ALTER TYPE public.job_category ADD VALUE IF NOT EXISTS 'Cyber';
ALTER TYPE public.job_category ADD VALUE IF NOT EXISTS 'IT';
ALTER TYPE public.job_category ADD VALUE IF NOT EXISTS 'Hardware';
ALTER TYPE public.job_category ADD VALUE IF NOT EXISTS 'UX/UI';

-- ------------------------------------------------------------
-- 2. Statuses
-- ------------------------------------------------------------
ALTER TABLE public.open_position DROP CONSTRAINT IF EXISTS open_position_status_check;
-- open: on the board · closed: taken down (by the company, or its board no longer lists it)
-- removed: taken down by Duallin · pending: ingested, waiting for review · stale: ingested, not seen lately
ALTER TABLE public.open_position ADD CONSTRAINT open_position_status_check
  CHECK (status IN ('open', 'closed', 'removed', 'pending', 'stale'));

-- ------------------------------------------------------------
-- 3. Ingestion columns
-- ------------------------------------------------------------
ALTER TABLE public.open_position
  ADD COLUMN IF NOT EXISTS ingest_source        text,         -- the agent (job_ingest_sources.source)
  ADD COLUMN IF NOT EXISTS ingest_board         text,         -- one employer's board, e.g. jobs.lever.co/mobileye
  ADD COLUMN IF NOT EXISTS ingest_external_id   text,         -- the listing's id within its board
  ADD COLUMN IF NOT EXISTS ingest_run_id        text,         -- the last run that saw it
  ADD COLUMN IF NOT EXISTS last_seen_at         timestamptz,
  ADD COLUMN IF NOT EXISTS ingest_closed_at     timestamptz,  -- set when a board completion closed it
  ADD COLUMN IF NOT EXISTS listing_url          text,
  ADD COLUMN IF NOT EXISTS workplace_type       text,
  ADD COLUMN IF NOT EXISTS experience_min_years smallint,
  ADD COLUMN IF NOT EXISTS experience_max_years smallint,
  ADD COLUMN IF NOT EXISTS linkedin_required    text,
  ADD COLUMN IF NOT EXISTS tender_number        text,
  ADD COLUMN IF NOT EXISTS apply_email          text,
  ADD COLUMN IF NOT EXISTS application_deadline date,
  ADD COLUMN IF NOT EXISTS application_notes    text,
  ADD COLUMN IF NOT EXISTS skills               text[],       -- short terms: tools, degrees, languages
  ADD COLUMN IF NOT EXISTS ingest_mode          text;         -- facts / full (see ingest_jobs)

CREATE UNIQUE INDEX IF NOT EXISTS open_position_ingest_key
  ON public.open_position (ingest_source, ingest_board, ingest_external_id)
  WHERE ingest_source IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_open_position_ingest_status
  ON public.open_position (ingest_source, status, last_seen_at)
  WHERE ingest_source IS NOT NULL;

-- job_id of an ingested job: numeric like every job id, in its own range (company jobs use 9e14+)
CREATE SEQUENCE IF NOT EXISTS public.job_ingest_job_id_seq;
REVOKE ALL ON SEQUENCE public.job_ingest_job_id_seq FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------
-- 4. Agents
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.job_ingest_sources (
  source          text        PRIMARY KEY CHECK (source ~ '^[a-z0-9][a-z0-9-]{1,39}$'),
  token_hash      text        NOT NULL CHECK (token_hash ~ '^[0-9a-f]{64}$'),   -- hex SHA-256 of the bearer token
  auto_publish    boolean     NOT NULL DEFAULT false,                           -- false: every new job waits for review
  active          boolean     NOT NULL DEFAULT true,
  created_at      timestamptz NOT NULL DEFAULT now(),
  last_request_at timestamptz
);
ALTER TABLE public.job_ingest_sources ADD COLUMN IF NOT EXISTS password_hash text;   -- hex SHA-256 of the intake password (a long random one)
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'job_ingest_sources_password_hash_check') THEN
    ALTER TABLE public.job_ingest_sources ADD CONSTRAINT job_ingest_sources_password_hash_check CHECK (password_hash ~ '^[0-9a-f]{64}$');
  END IF;
END $$;
ALTER TABLE public.job_ingest_sources ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.job_ingest_sources FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.job_ingest_sources TO service_role;

-- Intake sessions: what a sign-in on /job-intake returns (the token itself only goes to the browser)
CREATE TABLE IF NOT EXISTS public.job_ingest_sessions (
  token_hash   text        PRIMARY KEY CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  source       text        NOT NULL REFERENCES public.job_ingest_sources(source) ON DELETE CASCADE,
  created_at   timestamptz NOT NULL DEFAULT now(),
  last_used_at timestamptz NOT NULL DEFAULT now(),
  revoked_at   timestamptz
);
ALTER TABLE public.job_ingest_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.job_ingest_sessions FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.job_ingest_sessions TO service_role;

-- Boards whose employer agreed in writing to have its job texts shown (mode 'full'). Added by
-- hand in the SQL Editor when an agreement arrives; every other board is facts-only.
CREATE TABLE IF NOT EXISTS public.job_ingest_full_boards (
  source      text        NOT NULL REFERENCES public.job_ingest_sources(source) ON DELETE CASCADE,
  board       text        NOT NULL,
  agreed_by   text        NOT NULL,   -- who agreed, and how (e.g. "HR lead, e-mail 2027-01-05")
  created_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (source, board)
);
ALTER TABLE public.job_ingest_full_boards ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.job_ingest_full_boards FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.job_ingest_full_boards TO service_role;

-- ------------------------------------------------------------
-- 5. Reviews
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.job_ingest_reviews (
  job_row_id bigint      PRIMARY KEY REFERENCES public.open_position(id) ON DELETE CASCADE,
  decision   text        NOT NULL CHECK (decision IN ('approved', 'rejected')),
  decided_by uuid        NOT NULL,
  decided_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.job_ingest_reviews ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.job_ingest_reviews FROM anon, authenticated;
GRANT SELECT ON public.job_ingest_reviews TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.job_ingest_reviews TO service_role;
DROP POLICY IF EXISTS "Admins read job reviews" ON public.job_ingest_reviews;
CREATE POLICY "Admins read job reviews"
  ON public.job_ingest_reviews FOR SELECT TO authenticated
  USING (public.is_platform_admin());

-- ------------------------------------------------------------
-- 6. Text helpers (plain text in, plain or escaped text out)
-- ------------------------------------------------------------
-- A string (or number) value, control characters dropped, trimmed; NULL when empty or not text.
CREATE OR REPLACE FUNCTION public.job_ingest_plain(p jsonb)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN jsonb_typeof(p) IN ('string', 'number') THEN
    nullif(btrim(regexp_replace(replace(p #>> '{}', E'\r', ''), '[\x01-\x08\x0B\x0C\x0E-\x1F\x7F]', '', 'g')), '')
  END
$$;

-- One line of text for a field shown as-is (title, company, location): whitespace collapsed, no < >.
CREATE OR REPLACE FUNCTION public.job_ingest_line(p jsonb)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT nullif(btrim(regexp_replace(regexp_replace(public.job_ingest_plain(p), '[<>]', '', 'g'), '\s+', ' ', 'g')), '')
$$;

CREATE OR REPLACE FUNCTION public.job_ingest_esc(p text)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT replace(replace(replace(replace(replace(p, '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;'), '''', '&#39;')
$$;

-- A board id: the agent's stable name for one employer's board — host[/path] (jobs.lever.co/acme)
-- or a prefixed id (lever:acme). Lowercase, no scheme, no trailing slash; NULL when not valid.
CREATE OR REPLACE FUNCTION public.job_ingest_board(p text)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN v ~ '^[a-z0-9][a-z0-9.:_/-]*[a-z0-9]$' AND length(v) <= 200 THEN v END
  FROM (SELECT regexp_replace(regexp_replace(lower(btrim(coalesce(p, ''))), '^https?://', ''), '/+$', '') AS v) s
$$;

-- An http(s) address, or NULL.
CREATE OR REPLACE FUNCTION public.job_ingest_url(p jsonb)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN v ~* '^https?://[^[:space:]<>"'']+$' AND length(v) <= 1000 THEN v END
  FROM (SELECT public.job_ingest_plain(p) AS v) s
$$;

-- A YYYY-MM-DD date (a time part is ignored), or NULL.
CREATE OR REPLACE FUNCTION public.job_ingest_date(p jsonb)
RETURNS date
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v text := substring(public.job_ingest_plain(p) FROM '^\d{4}-\d{2}-\d{2}');
BEGIN
  IF v IS NULL THEN RETURN NULL; END IF;
  RETURN v::date;
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$;

-- A whole number between 0 and 50, or NULL.
CREATE OR REPLACE FUNCTION public.job_ingest_years(p jsonb)
RETURNS smallint
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN jsonb_typeof(p) = 'number' AND (p #>> '{}') ~ '^\d{1,2}$' AND (p #>> '{}')::int <= 50
              THEN (p #>> '{}')::smallint END
$$;

-- One language of the processed text → escaped HTML. NULL when it isn't complete and valid
-- (a summary and at least one requirement are required).
CREATE OR REPLACE FUNCTION public.job_ingest_section(p jsonb, p_lang text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_heads jsonb := CASE p_lang
    WHEN 'he' THEN '{"responsibilities": "תחומי אחריות", "requirements": "דרישות", "nice_to_have": "יתרון"}'::jsonb
    ELSE '{"responsibilities": "Responsibilities", "requirements": "Requirements", "nice_to_have": "Nice to have"}'::jsonb END;
  v_summary text;
  v_out text;
  v_key text;
  v_item jsonb;
  v_text text;
  v_items text;
  v_n integer;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN RETURN NULL; END IF;
  v_summary := public.job_ingest_plain(p -> 'summary');
  IF v_summary IS NULL OR length(v_summary) NOT BETWEEN 20 AND 3000 THEN RETURN NULL; END IF;
  v_out := '<p>' || replace(public.job_ingest_esc(v_summary), E'\n', '<br/>') || '</p>';

  FOREACH v_key IN ARRAY ARRAY['responsibilities', 'requirements', 'nice_to_have'] LOOP
    v_n := 0;
    v_items := '';
    IF jsonb_typeof(p -> v_key) = 'array' THEN
      IF jsonb_array_length(p -> v_key) > 30 THEN RETURN NULL; END IF;
      FOR v_item IN SELECT * FROM jsonb_array_elements(p -> v_key) LOOP
        v_text := public.job_ingest_plain(v_item);
        IF v_text IS NULL THEN CONTINUE; END IF;
        IF length(v_text) > 1000 THEN RETURN NULL; END IF;
        v_items := v_items || '<li>' || public.job_ingest_esc(regexp_replace(v_text, '\s+', ' ', 'g')) || '</li>';
        v_n := v_n + 1;
      END LOOP;
    ELSIF p ? v_key AND jsonb_typeof(p -> v_key) <> 'null' THEN
      RETURN NULL;
    END IF;
    IF v_key = 'requirements' AND v_n = 0 THEN RETURN NULL; END IF;
    IF v_n > 0 THEN
      v_out := v_out || '<h3>' || (v_heads ->> v_key) || '</h3><ul>' || v_items || '</ul>';
    END IF;
  END LOOP;
  RETURN v_out;
END;
$$;

-- Both languages → the shown description, in the same shape the AI step writes. NULL if either is missing.
CREATE OR REPLACE FUNCTION public.job_ingest_html(p_processed jsonb)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT '<div dir="ltr">' || en || '</div><hr/><div dir="rtl">' || he || '</div>'
  FROM (SELECT public.job_ingest_section(p_processed -> 'en', 'en') AS en,
               public.job_ingest_section(p_processed -> 'he', 'he') AS he) s
  WHERE jsonb_typeof(p_processed) = 'object'
$$;

-- The board's region filter value for a place as an agent writes it ("Tel Aviv-Yafo",
-- "Jerusalem (Talpiyot)", "בני ברק", "Jerusalem / Tel Aviv"): the first part of it that is a known
-- tech location. NULL when none is known — the job is still shown, just not under a region.
CREATE OR REPLACE FUNCTION public.job_ingest_region(p_location text)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  WITH parts AS (
    -- lower case, no quote marks, hyphens as spaces; split where several places are listed
    SELECT part, ord
    FROM regexp_split_to_table(
           regexp_replace(regexp_replace(lower(coalesce(p_location, '')), '[''’`"״׳]', '', 'g'), '[-_–]', ' ', 'g'),
           '\s*(/|\||;|,|\yor\y|\sאו\s|\+)\s*') WITH ORDINALITY t(part, ord)
  ),
  places(name, region) AS (VALUES
    -- remote
    ('remote', 'nationwide'), ('work from home', 'nationwide'), ('wfh', 'nationwide'), ('anywhere in israel', 'nationwide'),
    ('מרחוק', 'nationwide'), ('עבודה מהבית', 'nationwide'), ('כל הארץ', 'nationwide'),
    -- Jerusalem area
    ('jerusalem', 'jerusalem'), ('har hotzvim', 'jerusalem'), ('talpiot', 'jerusalem'), ('talpiyot', 'jerusalem'),
    ('malha', 'jerusalem'), ('givat shaul', 'jerusalem'), ('beit shemesh', 'jerusalem'), ('bet shemesh', 'jerusalem'),
    ('modiin illit', 'jerusalem'), ('modiin ilit', 'jerusalem'), ('beitar illit', 'jerusalem'), ('betar illit', 'jerusalem'),
    ('mevaseret zion', 'jerusalem'), ('mevaseret', 'jerusalem'), ('maale adumim', 'jerusalem'), ('mishor adumim', 'jerusalem'),
    ('ירושלים', 'jerusalem'), ('הר חוצבים', 'jerusalem'), ('תלפיות', 'jerusalem'), ('מלחה', 'jerusalem'), ('גבעת שאול', 'jerusalem'),
    ('בית שמש', 'jerusalem'), ('מודיעין עילית', 'jerusalem'), ('ביתר עילית', 'jerusalem'), ('מבשרת ציון', 'jerusalem'),
    ('מבשרת', 'jerusalem'), ('מעלה אדומים', 'jerusalem'), ('מישור אדומים', 'jerusalem'),
    -- center
    ('tel aviv', 'center'), ('jaffa', 'center'), ('yafo', 'center'), ('ramat gan', 'center'), ('givatayim', 'center'),
    ('bnei brak', 'center'), ('bnei barak', 'center'), ('bene beraq', 'center'), ('petah tikva', 'center'), ('petach tikva', 'center'),
    ('petah tiqva', 'center'), ('rosh haayin', 'center'), ('rosh ha ayin', 'center'), ('holon', 'center'), ('bat yam', 'center'),
    ('rishon lezion', 'center'), ('rishon letsiyon', 'center'), ('rehovot', 'center'), ('ness ziona', 'center'), ('nes ziona', 'center'),
    ('lod', 'center'), ('ramla', 'center'), ('yehud', 'center'), ('or yehuda', 'center'), ('airport city', 'center'),
    ('kiryat ono', 'center'), ('givat shmuel', 'center'), ('ganei tikva', 'center'), ('modiin', 'center'), ('shoham', 'center'),
    ('elad', 'center'), ('yavne', 'center'), ('gedera', 'center'), ('kfar qasim', 'center'), ('kafr qasim', 'center'),
    ('azrieli', 'center'), ('toha', 'center'), ('ramat hahayal', 'center'), ('ramat hachayal', 'center'),
    ('תל אביב', 'center'), ('יפו', 'center'), ('רמת גן', 'center'), ('גבעתיים', 'center'), ('בני ברק', 'center'),
    ('פתח תקווה', 'center'), ('פתח תקוה', 'center'), ('ראש העין', 'center'), ('חולון', 'center'), ('בת ים', 'center'),
    ('ראשון לציון', 'center'), ('רחובות', 'center'), ('נס ציונה', 'center'), ('לוד', 'center'), ('רמלה', 'center'),
    ('יהוד', 'center'), ('אור יהודה', 'center'), ('איירפורט סיטי', 'center'), ('קריית אונו', 'center'), ('קרית אונו', 'center'),
    ('גבעת שמואל', 'center'), ('גני תקווה', 'center'), ('מודיעין', 'center'), ('שוהם', 'center'), ('אלעד', 'center'),
    ('יבנה', 'center'), ('גדרה', 'center'), ('כפר קאסם', 'center'), ('רמת החייל', 'center'),
    -- Sharon
    ('herzliya', 'sharon'), ('herzlia', 'sharon'), ('raanana', 'sharon'), ('kfar saba', 'sharon'), ('kfar sava', 'sharon'),
    ('hod hasharon', 'sharon'), ('ramat hasharon', 'sharon'), ('netanya', 'sharon'), ('even yehuda', 'sharon'),
    ('kadima', 'sharon'), ('tzur yigal', 'sharon'), ('kochav yair', 'sharon'), ('hadera', 'sharon'), ('caesarea', 'sharon'),
    ('or akiva', 'sharon'), ('pardes hanna', 'sharon'), ('kfar yona', 'sharon'), ('tayibe', 'sharon'),
    ('הרצליה', 'sharon'), ('רעננה', 'sharon'), ('כפר סבא', 'sharon'), ('הוד השרון', 'sharon'), ('רמת השרון', 'sharon'),
    ('נתניה', 'sharon'), ('אבן יהודה', 'sharon'), ('קדימה', 'sharon'), ('צור יגאל', 'sharon'), ('כוכב יאיר', 'sharon'),
    ('חדרה', 'sharon'), ('קיסריה', 'sharon'), ('אור עקיבא', 'sharon'), ('פרדס חנה', 'sharon'), ('כפר יונה', 'sharon'), ('טייבה', 'sharon'),
    -- north
    ('haifa', 'north'), ('matam', 'north'), ('yokneam', 'north'), ('yoqneam', 'north'), ('nesher', 'north'), ('tirat carmel', 'north'),
    ('kiryat ata', 'north'), ('kiryat bialik', 'north'), ('kiryat motzkin', 'north'), ('kiryat yam', 'north'), ('krayot', 'north'),
    ('nazareth', 'north'), ('nof hagalil', 'north'), ('karmiel', 'north'), ('afula', 'north'), ('tiberias', 'north'),
    ('safed', 'north'), ('tzfat', 'north'), ('kiryat shmona', 'north'), ('migdal haemek', 'north'), ('tefen', 'north'),
    ('misgav', 'north'), ('zichron yaakov', 'north'), ('acre', 'north'), ('akko', 'north'), ('nahariya', 'north'), ('maalot', 'north'),
    ('חיפה', 'north'), ('מתם', 'north'), ('יקנעם', 'north'), ('נשר', 'north'), ('טירת כרמל', 'north'), ('קריית אתא', 'north'),
    ('קריית ביאליק', 'north'), ('קריית מוצקין', 'north'), ('קריית ים', 'north'), ('הקריות', 'north'), ('נצרת', 'north'),
    ('נוף הגליל', 'north'), ('כרמיאל', 'north'), ('עפולה', 'north'), ('טבריה', 'north'), ('צפת', 'north'), ('קריית שמונה', 'north'),
    ('מגדל העמק', 'north'), ('תפן', 'north'), ('משגב', 'north'), ('זכרון יעקב', 'north'), ('עכו', 'north'), ('נהריה', 'north'), ('מעלות', 'north'),
    -- south
    ('beer sheva', 'south'), ('beersheba', 'south'), ('beer sheba', 'south'), ('gav yam', 'south'), ('omer', 'south'),
    ('kiryat gat', 'south'), ('ashdod', 'south'), ('ashkelon', 'south'), ('sderot', 'south'), ('netivot', 'south'),
    ('ofakim', 'south'), ('dimona', 'south'), ('arad', 'south'), ('yeruham', 'south'), ('eilat', 'south'),
    ('באר שבע', 'south'), ('גב ים', 'south'), ('עומר', 'south'), ('קריית גת', 'south'), ('קרית גת', 'south'), ('אשדוד', 'south'),
    ('אשקלון', 'south'), ('שדרות', 'south'), ('נתיבות', 'south'), ('אופקים', 'south'), ('דימונה', 'south'), ('ערד', 'south'),
    ('ירוחם', 'south'), ('אילת', 'south')
  )
  -- whole words only (a Hebrew name may carry a one-letter prefix: "בירושלים"); within a part the
  -- longest name wins ("modiin illit" before "modiin")
  SELECT pl.region
  FROM parts pa
  JOIN places pl ON pa.part ~ ('(^|[^a-zא-ת])' || CASE WHEN pl.name ~ '[א-ת]' THEN '[ובלמהש]?' ELSE '' END
                               || pl.name || '($|[^a-zא-ת])')
  ORDER BY pa.ord, length(pl.name) DESC
  LIMIT 1
$$;

-- A facts-only job → the shown description: what the job is, in both languages, from its
-- facts alone, and a link to the original listing for the full text.
CREATE OR REPLACE FUNCTION public.job_ingest_facts_html(
  p_title text, p_company text, p_location text, p_listing_url text,
  p_employment text, p_workplace text, p_seniority text, p_exp_min smallint, p_exp_max smallint,
  p_skills text[], p_deadline date, p_tender text, p_notes text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_lang text;
  v_he boolean;
  v_items text;
  v_out text := '';
  v_val text;
BEGIN
  FOREACH v_lang IN ARRAY ARRAY['en', 'he'] LOOP
    v_he := v_lang = 'he';
    v_items := '';

    v_val := CASE p_employment
      WHEN 'full_time'  THEN CASE WHEN v_he THEN 'משרה מלאה' ELSE 'Full-time' END
      WHEN 'part_time'  THEN CASE WHEN v_he THEN 'משרה חלקית' ELSE 'Part-time' END
      WHEN 'internship' THEN CASE WHEN v_he THEN 'התמחות' ELSE 'Internship' END
      WHEN 'contract'   THEN CASE WHEN v_he THEN 'חוזה' ELSE 'Contract' END
      WHEN 'temporary'  THEN CASE WHEN v_he THEN 'זמנית' ELSE 'Temporary' END END;
    IF v_val IS NOT NULL THEN v_items := v_items || '<li>' || CASE WHEN v_he THEN 'היקף: ' ELSE 'Type: ' END || v_val || '</li>'; END IF;

    v_val := CASE p_workplace
      WHEN 'onsite' THEN CASE WHEN v_he THEN 'במשרד' ELSE 'On-site' END
      WHEN 'hybrid' THEN CASE WHEN v_he THEN 'היברידי' ELSE 'Hybrid' END
      WHEN 'remote' THEN CASE WHEN v_he THEN 'מרחוק' ELSE 'Remote' END END;
    IF v_val IS NOT NULL THEN v_items := v_items || '<li>' || CASE WHEN v_he THEN 'מודל עבודה: ' ELSE 'Workplace: ' END || v_val || '</li>'; END IF;

    v_val := CASE p_seniority
      WHEN 'intern'  THEN CASE WHEN v_he THEN 'סטאז''' ELSE 'Intern' END
      WHEN 'junior'  THEN CASE WHEN v_he THEN 'ג''וניור' ELSE 'Junior' END
      WHEN 'mid'     THEN CASE WHEN v_he THEN 'מיד' ELSE 'Mid' END
      WHEN 'senior'  THEN CASE WHEN v_he THEN 'סניור' ELSE 'Senior' END
      WHEN 'lead'    THEN CASE WHEN v_he THEN 'הובלת צוות' ELSE 'Lead' END
      WHEN 'manager' THEN CASE WHEN v_he THEN 'ניהול' ELSE 'Manager' END END;
    IF v_val IS NOT NULL THEN v_items := v_items || '<li>' || CASE WHEN v_he THEN 'רמה: ' ELSE 'Level: ' END || v_val || '</li>'; END IF;

    v_val := CASE
      WHEN p_exp_min IS NOT NULL AND p_exp_max IS NOT NULL AND p_exp_min <> p_exp_max
        THEN p_exp_min || '–' || p_exp_max || CASE WHEN v_he THEN ' שנים' ELSE ' years' END
      WHEN p_exp_min IS NOT NULL
        THEN p_exp_min || CASE WHEN p_exp_max IS NULL THEN '+' ELSE '' END || CASE WHEN v_he THEN ' שנים' ELSE ' years' END
      WHEN p_exp_max IS NOT NULL
        THEN CASE WHEN v_he THEN 'עד ' || p_exp_max || ' שנים' ELSE 'Up to ' || p_exp_max || ' years' END END;
    IF v_val IS NOT NULL THEN v_items := v_items || '<li>' || CASE WHEN v_he THEN 'ניסיון: ' ELSE 'Experience: ' END || v_val || '</li>'; END IF;

    IF cardinality(p_skills) > 0 THEN
      v_items := v_items || '<li>' || CASE WHEN v_he THEN 'כישורים: ' ELSE 'Skills: ' END
              || public.job_ingest_esc(array_to_string(p_skills, ', ')) || '</li>';
    END IF;
    IF p_deadline IS NOT NULL THEN
      v_items := v_items || '<li>' || CASE WHEN v_he THEN 'הגשה עד: ' ELSE 'Apply by: ' END || to_char(p_deadline, 'DD/MM/YYYY') || '</li>';
    END IF;
    IF p_tender IS NOT NULL THEN
      v_items := v_items || '<li>' || CASE WHEN v_he THEN 'מספר מכרז: ' ELSE 'Tender number: ' END || public.job_ingest_esc(p_tender) || '</li>';
    END IF;
    IF p_notes IS NOT NULL THEN
      v_items := v_items || '<li>' || CASE WHEN v_he THEN 'הערות: ' ELSE 'Notes: ' END || public.job_ingest_esc(p_notes) || '</li>';
    END IF;

    v_out := v_out || CASE WHEN v_he THEN '<hr/><div dir="rtl">' ELSE '<div dir="ltr">' END
      || '<p>' || public.job_ingest_esc(p_title) || CASE WHEN v_he THEN ' ב-' ELSE ' at ' END || public.job_ingest_esc(p_company)
      || CASE WHEN p_location IS NOT NULL AND p_location <> '' THEN ' · ' || public.job_ingest_esc(p_location) ELSE '' END || '</p>'
      || CASE WHEN v_items <> '' THEN '<ul>' || v_items || '</ul>' ELSE '' END
      || '<p>' || CASE WHEN v_he THEN 'התיאור המלא והגשת המועמדות באתר המעסיק: ' ELSE 'The full description and the application are on the employer''s site: ' END
      || '<a href="' || public.job_ingest_esc(p_listing_url) || '" target="_blank" rel="noopener noreferrer">'
      || CASE WHEN v_he THEN 'למודעה המקורית' ELSE 'the original listing' END || '</a></p></div>';
  END LOOP;
  RETURN v_out;
END;
$$;

-- ------------------------------------------------------------
-- 7. ingest_jobs — called by the ingest-jobs edge function with the agent's token.
--    SECURITY DEFINER (owner rights) confined to this function: it writes only ingested
--    rows of the token's own source, and nothing else.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.ingest_jobs(p_token text, p_request jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_src public.job_ingest_sources%ROWTYPE;
  v_source text;
  v_run text;
  v_jobs jsonb;
  v_completed jsonb;
  v_company_keys jsonb;

  v_job jsonb;
  v_idx integer;
  v_reason text;
  v_warn text[];
  v_ext text;
  v_board text;

  v_id bigint;
  v_status text;
  v_closed_at timestamptz;
  v_ingest_closed_at timestamptz;
  v_new_id bigint;
  v_new_status text;

  v_title text;
  v_company text;
  v_company_id integer;
  v_listing_url text;
  v_raw text;
  v_apply_url text;
  v_apply_email text;
  v_location text;
  v_workplace text;
  v_employment text;
  v_schedule text;
  v_seniority text;
  v_exp_min smallint;
  v_exp_max smallint;
  v_posted date;
  v_deadline date;
  v_salary text;
  v_linkedin text;
  v_tender text;
  v_notes text;
  v_html text;
  v_cats public.job_category[];
  v_cat_src jsonb;
  v_region text;
  v_mode text;
  v_store jsonb;
  v_skills text[];
  v_item text;

  v_b text;
  v_closed integer;
  v_stale integer := 0;
  v_inserted integer := 0;
  v_updated integer := 0;
  v_rejected jsonb := '[]'::jsonb;
  v_skipped jsonb := '[]'::jsonb;
  v_warnings jsonb := '[]'::jsonb;
  v_boards jsonb := '[]'::jsonb;
BEGIN
  -- ===== who is calling =====
  IF p_request IS NULL OR jsonb_typeof(p_request) <> 'object' THEN
    RAISE EXCEPTION 'invalid_request: the body must be a JSON object' USING ERRCODE = '22023';
  END IF;
  v_source := p_request ->> 'source';
  SELECT * INTO v_src FROM job_ingest_sources WHERE source = v_source AND active;
  IF NOT FOUND OR p_token IS NULL OR length(p_token) < 32 THEN
    RAISE EXCEPTION 'unauthorized' USING ERRCODE = '28000';
  END IF;
  -- the source's own key, or a live intake session of that source (used in the last 30 days)
  IF v_src.token_hash <> encode(sha256(convert_to(p_token, 'UTF8')), 'hex') THEN
    UPDATE job_ingest_sessions SET last_used_at = v_now
    WHERE token_hash = encode(sha256(convert_to(p_token, 'UTF8')), 'hex')
      AND source = v_source AND revoked_at IS NULL AND last_used_at > v_now - interval '30 days';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'unauthorized' USING ERRCODE = '28000';
    END IF;
  END IF;

  -- ===== the request's shape =====
  v_run := public.job_ingest_line(p_request -> 'run_id');
  IF v_run IS NULL OR length(v_run) > 100 THEN
    RAISE EXCEPTION 'invalid_request: run_id is required (up to 100 characters)' USING ERRCODE = '22023';
  END IF;
  v_jobs := coalesce(p_request -> 'jobs', '[]'::jsonb);
  IF jsonb_typeof(v_jobs) <> 'array' OR jsonb_array_length(v_jobs) > 100 THEN
    RAISE EXCEPTION 'invalid_request: jobs must be an array of up to 100' USING ERRCODE = '22023';
  END IF;
  v_completed := coalesce(p_request -> 'completed_boards', '[]'::jsonb);
  IF jsonb_typeof(v_completed) <> 'array' OR jsonb_array_length(v_completed) > 200 THEN
    RAISE EXCEPTION 'invalid_request: completed_boards must be an array of up to 200' USING ERRCODE = '22023';
  END IF;

  -- ===== jobs nobody has confirmed for 7 days leave the board (they come back when seen) =====
  UPDATE open_position SET status = 'stale'
  WHERE ingest_source = v_source AND status = 'open' AND last_seen_at < v_now - interval '7 days';
  GET DIAGNOSTICS v_stale = ROW_COUNT;

  -- ===== each job =====
  FOR v_job, v_idx IN SELECT e.value, e.ordinality::integer FROM jsonb_array_elements(v_jobs) WITH ORDINALITY e LOOP
    BEGIN
      v_reason := NULL;
      v_warn := ARRAY[]::text[];
      v_ext := NULL; v_board := NULL; v_id := NULL; v_status := NULL; v_closed_at := NULL; v_ingest_closed_at := NULL;

      IF jsonb_typeof(v_job) IS DISTINCT FROM 'object' THEN
        v_rejected := v_rejected || jsonb_build_object('index', v_idx, 'reason', 'a job must be a JSON object');
        CONTINUE;
      END IF;

      -- identity
      v_ext := public.job_ingest_line(v_job -> 'external_id');
      v_board := public.job_ingest_board(v_job ->> 'board');
      IF v_ext IS NULL OR length(v_ext) > 300 THEN
        v_rejected := v_rejected || jsonb_build_object('index', v_idx, 'board', v_job ->> 'board', 'reason', 'external_id is required (up to 300 characters)');
        CONTINUE;
      END IF;
      IF v_board IS NULL THEN
        v_rejected := v_rejected || jsonb_build_object('index', v_idx, 'external_id', v_ext, 'reason', 'board is required: letters, digits and . : _ / - (e.g. lever:acme or jobs.lever.co/acme)');
        CONTINUE;
      END IF;

      SELECT id, status, closed_at, ingest_closed_at INTO v_id, v_status, v_closed_at, v_ingest_closed_at
      FROM open_position
      WHERE ingest_source = v_source AND ingest_board = v_board AND ingest_external_id = v_ext;

      -- mode: facts unless the employer agreed to have its texts shown (job_ingest_full_boards)
      v_mode := coalesce(v_job ->> 'mode', 'facts');
      IF v_mode NOT IN ('facts', 'full') THEN
        v_reason := 'mode must be facts or full';
      ELSIF v_mode = 'full' AND NOT EXISTS (SELECT 1 FROM job_ingest_full_boards f WHERE f.source = v_source AND f.board = v_board) THEN
        v_mode := 'facts';
        v_warn := array_append(v_warn, 'this board is not approved for full mode; saved as facts and its text was discarded');
      ELSIF v_mode = 'facts' AND (v_job ? 'raw_description' OR v_job ? 'processed') THEN
        v_warn := array_append(v_warn, 'raw_description / processed are not used in facts mode and were discarded');
      END IF;
      -- in facts mode no text from the source is kept anywhere, the stored raw item included
      v_store := CASE WHEN v_mode = 'full' THEN v_job ELSE v_job - 'raw_description' - 'processed' END;

      -- required content
      v_title := public.job_ingest_line(v_job -> 'title');
      v_company := public.job_ingest_line(v_job -> 'company_name');
      v_listing_url := public.job_ingest_url(v_job -> 'listing_url');
      v_raw := CASE WHEN v_mode = 'full' THEN public.job_ingest_plain(v_job -> 'raw_description') END;
      v_apply_url := public.job_ingest_url(v_job -> 'apply_url');
      v_apply_email := lower(public.job_ingest_line(v_job -> 'apply_email'));
      IF v_apply_email IS NOT NULL AND (length(v_apply_email) > 200 OR v_apply_email !~ '^[^@[:space:]"'']+@[^@[:space:]"'']+\.[a-z]{2,}$') THEN
        v_warn := array_append(v_warn, 'apply_email is not a valid address and was ignored'); v_apply_email := NULL;
      END IF;
      IF v_job ? 'apply_url' AND jsonb_typeof(v_job -> 'apply_url') <> 'null' AND v_apply_url IS NULL THEN
        v_warn := array_append(v_warn, 'apply_url is not an http(s) address and was ignored');
      END IF;

      IF v_reason IS NOT NULL THEN NULL;
      ELSIF v_title IS NULL OR length(v_title) > 200 THEN v_reason := 'title is required (up to 200 characters)';
      ELSIF v_company IS NULL OR length(v_company) > 200 THEN v_reason := 'company_name is required (up to 200 characters)';
      ELSIF v_listing_url IS NULL THEN v_reason := 'listing_url is required (an http(s) address)';
      ELSIF v_mode = 'full' AND (v_raw IS NULL OR length(v_raw) < 80) THEN v_reason := 'raw_description is required in full mode (at least 80 characters)';
      ELSIF v_mode = 'full' AND length(v_raw) > 20000 THEN v_reason := 'raw_description is longer than 20000 characters';
      ELSIF v_apply_url IS NULL AND v_apply_email IS NULL THEN v_reason := 'apply_url or apply_email is required';
      END IF;

      IF v_reason IS NOT NULL THEN
        -- still listed at its board: it counts as seen, so a completion won't close it
        IF v_id IS NOT NULL THEN
          UPDATE open_position
          SET last_seen_at = v_now, ingest_run_id = v_run,
              status = CASE WHEN status = 'stale' THEN 'open' ELSE status END
          WHERE id = v_id;
        END IF;
        v_rejected := v_rejected || jsonb_build_object('index', v_idx, 'external_id', v_ext, 'board', v_board, 'reason', v_reason);
        CONTINUE;
      END IF;

      -- optional fields: a bad value is dropped with a warning, the job is still saved
      v_location := public.job_ingest_line(v_job -> 'location');
      IF length(v_location) > 200 THEN v_warn := array_append(v_warn, 'location is longer than 200 characters and was ignored'); v_location := NULL; END IF;

      v_workplace := v_job ->> 'workplace_type';
      IF v_workplace IS NOT NULL AND v_workplace NOT IN ('onsite', 'hybrid', 'remote') THEN
        v_warn := array_append(v_warn, 'workplace_type is not one of onsite/hybrid/remote and was ignored'); v_workplace := NULL;
      END IF;

      v_employment := NULL; v_schedule := NULL;
      CASE v_job ->> 'employment_type'
        WHEN 'full_time'  THEN v_employment := 'Full-time';  v_schedule := 'Full Time';
        WHEN 'part_time'  THEN v_employment := 'Part-time';  v_schedule := 'Part Time';
        WHEN 'internship' THEN v_employment := 'Internship'; v_schedule := 'Internship';
        WHEN 'contract'   THEN v_employment := 'Contract';
        WHEN 'temporary'  THEN v_employment := 'Temporary';
        ELSE IF v_job ->> 'employment_type' IS NOT NULL THEN v_warn := array_append(v_warn, 'employment_type is not a known value and was ignored'); END IF;
      END CASE;

      v_exp_min := public.job_ingest_years(v_job -> 'experience_min_years');
      v_exp_max := public.job_ingest_years(v_job -> 'experience_max_years');
      IF (v_exp_min IS NULL AND jsonb_typeof(v_job -> 'experience_min_years') NOT IN ('null'))
         OR (v_exp_max IS NULL AND jsonb_typeof(v_job -> 'experience_max_years') NOT IN ('null')) THEN
        v_warn := array_append(v_warn, 'experience years must be whole numbers 0–50; a bad value was ignored');
      END IF;
      IF v_exp_min IS NOT NULL AND v_exp_max IS NOT NULL AND v_exp_max < v_exp_min THEN
        v_warn := array_append(v_warn, 'experience_max_years is below experience_min_years; both were ignored'); v_exp_min := NULL; v_exp_max := NULL;
      END IF;

      -- seniority_level keeps the board's existing vocabulary (labels, or years as a number)
      -- the board's region filter: a remote job is nationwide, otherwise by the place
      v_region := CASE WHEN v_workplace = 'remote' THEN 'nationwide' ELSE public.job_ingest_region(v_location) END;

      v_seniority := CASE v_job ->> 'seniority'
        WHEN 'intern' THEN 'Internship' WHEN 'junior' THEN 'Junior' WHEN 'mid' THEN 'Mid'
        WHEN 'senior' THEN 'Senior' WHEN 'lead' THEN 'Senior' WHEN 'manager' THEN 'Management' END;
      IF v_seniority IS NULL AND v_job ->> 'seniority' IS NOT NULL THEN
        v_warn := array_append(v_warn, 'seniority is not a known value and was ignored');
      END IF;
      IF v_seniority IS NULL AND v_exp_min IS NOT NULL THEN v_seniority := v_exp_min::text; END IF;

      v_posted := public.job_ingest_date(v_job -> 'posted_at');
      v_deadline := public.job_ingest_date(v_job -> 'application_deadline');
      IF (v_posted IS NULL AND jsonb_typeof(v_job -> 'posted_at') NOT IN ('null'))
         OR (v_deadline IS NULL AND jsonb_typeof(v_job -> 'application_deadline') NOT IN ('null')) THEN
        v_warn := array_append(v_warn, 'dates must be YYYY-MM-DD; a bad value was ignored');
      END IF;

      v_salary := public.job_ingest_line(v_job -> 'salary');
      IF length(v_salary) > 80 THEN v_warn := array_append(v_warn, 'salary is longer than 80 characters and was ignored'); v_salary := NULL; END IF;

      -- true / false are accepted as yes / no
      v_linkedin := CASE v_job ->> 'linkedin_required' WHEN 'true' THEN 'yes' WHEN 'false' THEN 'no'
                         ELSE coalesce(v_job ->> 'linkedin_required', 'unknown') END;
      IF v_linkedin NOT IN ('yes', 'no', 'unknown') THEN
        v_warn := array_append(v_warn, 'linkedin_required is not yes/no/unknown; saved as unknown'); v_linkedin := 'unknown';
      END IF;

      v_tender := public.job_ingest_line(v_job -> 'tender_number');
      IF length(v_tender) > 100 THEN v_warn := array_append(v_warn, 'tender_number is longer than 100 characters and was ignored'); v_tender := NULL; END IF;

      v_notes := public.job_ingest_line(v_job -> 'application_notes');
      IF length(v_notes) > 500 THEN v_warn := array_append(v_warn, 'application_notes is longer than 500 characters and was ignored'); v_notes := NULL; END IF;

      -- skills: up to 20 short terms, duplicates and bad items dropped
      v_skills := ARRAY[]::text[];
      IF jsonb_typeof(v_job -> 'skills') = 'array' THEN
        FOR v_item IN SELECT public.job_ingest_line(e.v) FROM jsonb_array_elements(v_job -> 'skills') AS e(v) LOOP
          IF v_item IS NULL OR length(v_item) > 40 THEN
            v_warn := array_append(v_warn, 'a skill that is empty or longer than 40 characters was ignored');
          ELSIF cardinality(v_skills) >= 20 THEN
            v_warn := array_append(v_warn, 'skills beyond the first 20 were ignored'); EXIT;
          ELSIF NOT lower(v_item) = ANY (SELECT lower(x) FROM unnest(v_skills) x) THEN
            v_skills := array_append(v_skills, v_item);
          END IF;
        END LOOP;
      ELSIF v_job ? 'skills' AND jsonb_typeof(v_job -> 'skills') <> 'null' THEN
        v_warn := array_append(v_warn, 'skills must be an array and was ignored');
      END IF;

      -- the shown description: built here from the facts, or (full mode) from the agent's
      -- rewritten text; full mode without valid text → NULL, and the AI step writes it
      v_html := NULL;
      v_cat_src := v_job -> 'categories';
      IF v_mode = 'facts' THEN
        v_html := public.job_ingest_facts_html(v_title, v_company, v_location, v_listing_url,
                    v_job ->> 'employment_type', v_workplace, v_job ->> 'seniority', v_exp_min, v_exp_max,
                    v_skills, v_deadline, v_tender, v_notes);
      ELSIF jsonb_typeof(v_job -> 'processed') = 'object' THEN
        v_html := public.job_ingest_html(v_job -> 'processed');
        IF v_html IS NULL THEN
          v_warn := array_append(v_warn, 'processed was incomplete or not valid and was ignored; the job will be processed by Duallin');
        ELSIF jsonb_typeof(v_job #> '{processed,categories}') = 'array' THEN
          v_cat_src := v_job #> '{processed,categories}';
        END IF;
      ELSIF v_job ? 'processed' AND jsonb_typeof(v_job -> 'processed') <> 'null' THEN
        v_warn := array_append(v_warn, 'processed must be an object and was ignored');
      END IF;

      -- known categories, up to 3, in the agent's order (first = main); the list is the
      -- job_category enum, written out because values added above can't be read from the enum
      -- before this commits
      SELECT coalesce(array_agg(c::public.job_category ORDER BY pos), '{}') INTO v_cats
      FROM (SELECT c, min(pos) AS pos
            FROM jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_cat_src) = 'array' THEN v_cat_src ELSE '[]'::jsonb END)
              WITH ORDINALITY e(c, pos)
            WHERE c IN ('Development', 'DevOps', 'QA', 'Data', 'Cyber', 'IT', 'Hardware', 'UX/UI', 'Product', 'Management')
            GROUP BY c
            ORDER BY min(pos)
            LIMIT 3) s;

      IF v_id IS NULL THEN
        -- ===== a new job =====
        IF v_company_keys IS NULL THEN
          -- company name key → id, built once per request; a key shared by two companies matches neither
          SELECT coalesce(jsonb_object_agg(k, CASE WHEN n = 1 THEN cid END), '{}'::jsonb) INTO v_company_keys
          FROM (SELECT k, min(c.id) AS cid, count(DISTINCT c.id) AS n
                FROM companies c,
                     LATERAL unnest(ARRAY[public.job_company_key(c.name), public.job_company_key(c.import_name), public.job_company_key(c.name_he)]) k
                WHERE k IS NOT NULL
                GROUP BY k) s;
        END IF;
        v_company_id := (v_company_keys ->> public.job_company_key(v_company))::integer;

        v_new_id := NULL;
        INSERT INTO open_position (
          job_id, job_title, company_name, company_id, location, apply_link, employment_type, work_schedule,
          source, time_posted, job_description, job_description_html, categories, seniority_level, salary_range,
          original_source_json, created_at, status,
          ingest_source, ingest_board, ingest_external_id, ingest_run_id, last_seen_at, listing_url,
          workplace_type, experience_min_years, experience_max_years, linkedin_required, tender_number,
          apply_email, application_deadline, application_notes, skills, ingest_mode, location_region)
        VALUES (
          (800000000000000 + nextval('public.job_ingest_job_id_seq'))::text, v_title, v_company, v_company_id,
          coalesce(v_location, ''), coalesce(v_apply_url, 'mailto:' || v_apply_email), v_employment, v_schedule,
          v_source, to_char(coalesce(v_posted, (v_now AT TIME ZONE 'Asia/Jerusalem')::date), 'FMDD/FMMM/YYYY'),
          coalesce(v_raw, ''), v_html, v_cats, v_seniority, v_salary,
          v_store, v_now, CASE WHEN v_src.auto_publish THEN 'open' ELSE 'pending' END,
          v_source, v_board, v_ext, v_run, v_now, v_listing_url,
          v_workplace, v_exp_min, v_exp_max, v_linkedin, v_tender,
          v_apply_email, v_deadline, v_notes, v_skills, v_mode, v_region)
        RETURNING id INTO v_new_id;

        IF v_new_id IS NULL THEN
          -- open_position_guard skipped it: the company manages its own page and publishes there
          v_skipped := v_skipped || jsonb_build_object('external_id', v_ext, 'board', v_board, 'reason', 'the company manages its own duallin page');
          CONTINUE;
        END IF;
        v_inserted := v_inserted + 1;
      ELSE
        -- ===== a job we already have =====
        v_new_status := v_status;
        -- seen again after going stale, or after its board's completion closed it (a closing by
        -- the company or by Duallin is never undone here)
        IF v_status = 'stale'
           OR (v_status = 'closed' AND v_ingest_closed_at IS NOT NULL AND v_closed_at = v_ingest_closed_at) THEN
          v_new_status := CASE
            WHEN v_status = 'stale' OR v_src.auto_publish
                 OR EXISTS (SELECT 1 FROM job_ingest_reviews r WHERE r.job_row_id = v_id AND r.decision = 'approved')
            THEN 'open' ELSE 'pending' END;
        END IF;

        UPDATE open_position SET
          job_title = v_title,
          company_name = CASE WHEN company_id IS NULL THEN v_company ELSE company_name END,
          location = coalesce(v_location, location),
          location_region = coalesce(v_region, location_region),
          apply_link = coalesce(v_apply_url, 'mailto:' || v_apply_email),
          employment_type = coalesce(v_employment, employment_type),
          work_schedule = coalesce(v_schedule, work_schedule),
          job_description = coalesce(v_raw, ''),
          job_description_html = coalesce(v_html, job_description_html),
          categories = CASE WHEN v_html IS NOT NULL OR cardinality(v_cats) > 0 THEN v_cats ELSE categories END,
          seniority_level = coalesce(v_seniority, seniority_level),
          salary_range = v_salary,
          original_source_json = v_store,
          listing_url = v_listing_url,
          skills = v_skills,
          ingest_mode = v_mode,
          workplace_type = v_workplace,
          experience_min_years = v_exp_min,
          experience_max_years = v_exp_max,
          linkedin_required = v_linkedin,
          tender_number = v_tender,
          apply_email = v_apply_email,
          application_deadline = v_deadline,
          application_notes = v_notes,
          ingest_run_id = v_run,
          last_seen_at = v_now,
          status = v_new_status,
          closed_at = CASE WHEN v_new_status = v_status THEN closed_at ELSE NULL END,
          ingest_closed_at = CASE WHEN v_new_status = v_status THEN ingest_closed_at ELSE NULL END
        WHERE id = v_id;
        v_updated := v_updated + 1;
      END IF;

      IF cardinality(v_warn) > 0 THEN
        v_warnings := v_warnings || jsonb_build_object('external_id', v_ext, 'board', v_board, 'warnings', to_jsonb(v_warn));
      END IF;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'ingest_jobs: job % (%/%) failed: % %', v_idx, v_board, v_ext, SQLSTATE, SQLERRM;
      v_rejected := v_rejected || jsonb_build_object('index', v_idx, 'external_id', v_ext, 'board', v_board, 'reason', 'could not be saved (' || SQLSTATE || ')');
    END;
  END LOOP;

  -- ===== boards the agent scanned completely: their unseen jobs close =====
  FOR v_b IN SELECT DISTINCT public.job_ingest_board(x) FROM jsonb_array_elements_text(v_completed) x LOOP
    IF v_b IS NULL THEN
      v_warnings := v_warnings || jsonb_build_object('warnings', jsonb_build_array('a completed_boards entry is not a valid board and was ignored'));
      CONTINUE;
    END IF;
    -- a "complete" board with none of its jobs seen in this run is far more likely a broken
    -- scan than an empty board: close nothing (its jobs go stale on their own if truly gone)
    IF NOT EXISTS (SELECT 1 FROM open_position WHERE ingest_source = v_source AND ingest_board = v_b AND ingest_run_id = v_run) THEN
      v_boards := v_boards || jsonb_build_object('board', v_b, 'closed', 0, 'note', 'no job of this board was seen in this run; nothing was closed');
      CONTINUE;
    END IF;
    UPDATE open_position SET status = 'closed', closed_at = v_now, ingest_closed_at = v_now
    WHERE ingest_source = v_source AND ingest_board = v_b
      AND ingest_run_id IS DISTINCT FROM v_run
      AND status IN ('open', 'stale', 'pending');
    GET DIAGNOSTICS v_closed = ROW_COUNT;
    v_boards := v_boards || jsonb_build_object('board', v_b, 'closed', v_closed);
  END LOOP;

  UPDATE job_ingest_sources SET last_request_at = v_now WHERE source = v_source;

  RETURN jsonb_build_object(
    'inserted', v_inserted,
    'updated', v_updated,
    'rejected', v_rejected,
    'skipped', v_skipped,
    'warnings', v_warnings,
    'boards_completed', v_boards,
    'marked_stale', v_stale);
END;
$$;
REVOKE ALL ON FUNCTION public.ingest_jobs(text, jsonb) FROM PUBLIC, authenticated;
GRANT EXECUTE ON FUNCTION public.ingest_jobs(text, jsonb) TO anon, service_role;

-- jobs ingested before regions existed get theirs now (only ingested jobs, only where missing)
UPDATE public.open_position
SET location_region = CASE WHEN workplace_type = 'remote' THEN 'nationwide' ELSE public.job_ingest_region(location) END
WHERE ingest_source IS NOT NULL AND location_region IS NULL
  AND (workplace_type = 'remote' OR public.job_ingest_region(location) IS NOT NULL);

-- ------------------------------------------------------------
-- 7b. Intake sessions — sign in on /job-intake with the source's intake password
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.job_intake_login(p_source text, p_password text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_token text;
BEGIN
  IF p_password IS NULL OR length(p_password) < 20
     OR NOT EXISTS (SELECT 1 FROM job_ingest_sources
                    WHERE source = p_source AND active AND password_hash IS NOT NULL
                      AND password_hash = encode(sha256(convert_to(p_password, 'UTF8')), 'hex')) THEN
    PERFORM pg_sleep(1);   -- slows guessing; the password is long and random anyway
    RAISE EXCEPTION 'unauthorized' USING ERRCODE = '28000';
  END IF;
  -- two random UUIDs: 244 random bits
  v_token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  INSERT INTO job_ingest_sessions (token_hash, source) VALUES (encode(sha256(convert_to(v_token, 'UTF8')), 'hex'), p_source);
  RETURN jsonb_build_object('source', p_source, 'token', v_token);
END;
$$;
REVOKE ALL ON FUNCTION public.job_intake_login(text, text) FROM PUBLIC, authenticated;
GRANT EXECUTE ON FUNCTION public.job_intake_login(text, text) TO anon, service_role;

CREATE OR REPLACE FUNCTION public.job_intake_logout(p_token text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  UPDATE job_ingest_sessions SET revoked_at = now()
  WHERE token_hash = encode(sha256(convert_to(coalesce(p_token, ''), 'UTF8')), 'hex') AND revoked_at IS NULL
$$;
REVOKE ALL ON FUNCTION public.job_intake_logout(text) FROM PUBLIC, authenticated;
GRANT EXECUTE ON FUNCTION public.job_intake_logout(text) TO anon, service_role;

-- ------------------------------------------------------------
-- 8. Review — a Duallin admin, in her own session
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.review_ingested_job(p_job_row_id bigint, p_decision text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status text;
  v_source text;
BEGIN
  IF NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'Only Duallin admins review ingested jobs' USING ERRCODE = '42501';
  END IF;
  IF p_decision IS NULL OR p_decision NOT IN ('approved', 'rejected') THEN
    RAISE EXCEPTION 'decision must be approved or rejected' USING ERRCODE = '22023';
  END IF;
  SELECT status, ingest_source INTO v_status, v_source FROM open_position WHERE id = p_job_row_id FOR UPDATE;
  IF v_source IS NULL THEN
    RAISE EXCEPTION 'Not an ingested job' USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO job_ingest_reviews (job_row_id, decision, decided_by)
  VALUES (p_job_row_id, p_decision, auth.uid())
  ON CONFLICT (job_row_id) DO UPDATE SET decision = EXCLUDED.decision, decided_by = EXCLUDED.decided_by, decided_at = now();

  -- the status change goes through open_position_guard as this admin (it allows her a status change only)
  IF p_decision = 'approved' AND v_status IN ('pending', 'removed') THEN
    UPDATE open_position SET status = 'open' WHERE id = p_job_row_id;
  ELSIF p_decision = 'rejected' AND v_status <> 'removed' THEN
    UPDATE open_position SET status = 'removed' WHERE id = p_job_row_id;
  END IF;
  RETURN (SELECT status FROM open_position WHERE id = p_job_row_id);
END;
$$;
REVOKE ALL ON FUNCTION public.review_ingested_job(bigint, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.review_ingested_job(bigint, text) TO authenticated, service_role;

-- ------------------------------------------------------------
-- 9. Self-check (throw-away rows, undone at the end)
-- ------------------------------------------------------------
DO $$
DECLARE
  v_problems text := '';
  v_before integer;
  v_n integer;
  v_res jsonb;
  v_token text := 'selfcheck-' || md5(random()::text) || md5(random()::text);
  v_req jsonb;
  v_job_a jsonb;
  v_job_b jsonb;
  v_a bigint;
  v_b bigint;
  v_html text;
  v_status text;
  v_admin uuid := gen_random_uuid();
  v_job_f jsonb;
  v_job_g jsonb;
  v_session jsonb;
  v_f bigint;
  v_g bigint;
BEGIN
  SELECT count(*) INTO v_before FROM open_position;
  BEGIN
    INSERT INTO job_ingest_sources (source, token_hash) VALUES ('selfcheck-7f3a', encode(sha256(convert_to(v_token, 'UTF8')), 'hex'));
    INSERT INTO job_ingest_full_boards (source, board, agreed_by) VALUES ('selfcheck-7f3a', 'jobs.example-7f3a.test/acme', 'self-check');

    v_job_a := jsonb_build_object(
      'external_id', 'A-1', 'board', 'https://Jobs.Example-7f3a.test/acme/', 'listing_url', 'https://jobs.example-7f3a.test/acme/A-1',
      'title', 'QA <b>Engineer</b>', 'company_name', 'Selfcheck Ingest 7f3a', 'apply_url', 'https://jobs.example-7f3a.test/acme/A-1/apply',
      'raw_description', repeat('We are looking for a careful QA engineer. ', 4),
      'employment_type', 'full_time', 'seniority', 'junior', 'experience_min_years', 1, 'experience_max_years', 3,
      'linkedin_required', 'no', 'workplace_type', 'moon',
      'processed', jsonb_build_object(
        'en', jsonb_build_object('summary', 'Test the product <script>alert(1)</script> carefully.', 'requirements', jsonb_build_array('1+ years of QA', '')),
        'he', jsonb_build_object('summary', 'בדיקות של המוצר בצורה יסודית ומדויקת.', 'requirements', jsonb_build_array('שנת ניסיון בבדיקות')),
        'categories', jsonb_build_array('QA', 'Astrology')));
    v_job_b := jsonb_build_object(
      'external_id', 'B-2', 'board', 'jobs.example-7f3a.test/acme', 'listing_url', 'https://jobs.example-7f3a.test/acme/B-2',
      'title', 'Data Analyst', 'company_name', 'Selfcheck Ingest 7f3a', 'apply_email', 'Jobs@Example-7f3a.test',
      'raw_description', repeat('An analyst role working with data every day. ', 4));
    v_job_a := v_job_a || '{"mode": "full"}';
    v_job_b := v_job_b || '{"mode": "full"}';
    -- F: facts mode, sends text anyway (must be discarded); G: full mode on a board nobody approved
    v_job_f := jsonb_build_object(
      'mode', 'facts', 'external_id', 'F-1', 'board', 'lever:selfcheck-7f3a', 'listing_url', 'https://jobs.example-7f3a.test/f/1',
      'title', 'Release <i>Integrator</i>', 'company_name', 'Selfcheck Ingest 7f3a', 'apply_url', 'https://jobs.example-7f3a.test/f/1/apply',
      'location', 'Jerusalem', 'employment_type', 'full_time', 'workplace_type', 'hybrid', 'seniority', 'junior',
      'experience_min_years', 2, 'skills', jsonb_build_array('Python', 'C++', 'python', '<b>Jenkins</b>', repeat('x', 41)),
      'categories', jsonb_build_array('QA', 'Development', 'Astrology'), 'application_deadline', '2027-01-15', 'tender_number', '43/26',
      'raw_description', 'SECRET ORIGINAL TEXT that must never be stored anywhere at all, not even in the raw item.',
      'processed', jsonb_build_object('en', jsonb_build_object('summary', 'SECRET REWRITE that must not be shown', 'requirements', jsonb_build_array('x'))));
    v_job_g := jsonb_build_object(
      'mode', 'full', 'external_id', 'G-1', 'board', 'lever:selfcheck-7f3a', 'listing_url', 'https://jobs.example-7f3a.test/g/1',
      'title', 'Data Engineer', 'company_name', 'Selfcheck Ingest 7f3a', 'apply_email', 'jobs@example-7f3a.test',
      'raw_description', repeat('SECRET ORIGINAL TEXT of an unapproved board. ', 3));
    v_req := jsonb_build_object('source', 'selfcheck-7f3a', 'run_id', 'r1', 'jobs', jsonb_build_array(
      v_job_a, v_job_b, v_job_f, v_job_g,
      jsonb_build_object('external_id', 'C-3', 'board', 'jobs.example-7f3a.test/acme', 'listing_url', 'https://x.test/c',
                         'title', 'Short', 'company_name', 'Selfcheck Ingest 7f3a', 'apply_url', 'https://x.test/c', 'raw_description', 'too short', 'mode', 'full')));

    -- a wrong token is refused
    BEGIN
      PERFORM public.ingest_jobs(v_token || 'x', v_req);
      v_problems := v_problems || ' a wrong token was accepted;';
    EXCEPTION WHEN SQLSTATE '28000' THEN NULL;
    END;

    -- first run: four saved, one rejected, nothing published
    v_res := public.ingest_jobs(v_token, v_req);
    IF (v_res ->> 'inserted')::int <> 4 OR jsonb_array_length(v_res -> 'rejected') <> 1 THEN
      v_problems := v_problems || ' first run: expected 4 inserted / 1 rejected, got ' || v_res::text || ';';
    END IF;

    -- facts mode: a description built from the facts, a link to the original, no source text anywhere
    SELECT id INTO v_f FROM open_position WHERE ingest_source = 'selfcheck-7f3a' AND ingest_board = 'lever:selfcheck-7f3a' AND ingest_external_id = 'F-1';
    SELECT id INTO v_g FROM open_position WHERE ingest_source = 'selfcheck-7f3a' AND ingest_board = 'lever:selfcheck-7f3a' AND ingest_external_id = 'G-1';
    -- (the test uses only categories that existed before: new enum values can't be used in this transaction)
    IF NOT EXISTS (SELECT 1 FROM open_position WHERE id = v_f AND status = 'pending' AND ingest_mode = 'facts'
                   AND job_description = '' AND original_source_json::text NOT LIKE '%SECRET%' AND job_description_html NOT LIKE '%SECRET%'
                   AND job_description_html LIKE '<div dir="ltr">%href="https://jobs.example-7f3a.test/f/1"%</div><hr/><div dir="rtl">%</div>'
                   AND job_description_html LIKE '%2+ years%' AND job_description_html LIKE '%15/01/2027%' AND job_description_html LIKE '%43/26%'
                   AND job_description_html NOT LIKE '%<b>%' AND job_description_html NOT LIKE '%<i>%'
                   AND skills = ARRAY['Python', 'C++', 'bJenkins/b'] AND cardinality(categories) = 2) THEN
      v_problems := v_problems || ' a facts-mode job was not built from its facts alone;';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM open_position WHERE id = v_g AND ingest_mode = 'facts' AND job_description = ''
                   AND original_source_json::text NOT LIKE '%SECRET%' AND job_description_html IS NOT NULL) THEN
      v_problems := v_problems || ' full mode on an unapproved board kept its text;';
    END IF;
    SELECT id, job_description_html, status INTO v_a, v_html, v_status FROM open_position
    WHERE ingest_source = 'selfcheck-7f3a' AND ingest_board = 'jobs.example-7f3a.test/acme' AND ingest_external_id = 'A-1';
    SELECT id INTO v_b FROM open_position
    WHERE ingest_source = 'selfcheck-7f3a' AND ingest_board = 'jobs.example-7f3a.test/acme' AND ingest_external_id = 'B-2';
    IF v_a IS NULL OR v_b IS NULL THEN v_problems := v_problems || ' the saved jobs were not found under their normalized board;'; END IF;
    IF v_status IS DISTINCT FROM 'pending' THEN v_problems := v_problems || ' a new job was not left pending;'; END IF;
    IF v_html IS NULL OR v_html LIKE '%<script%' OR v_html NOT LIKE '%&lt;script&gt;%' OR v_html NOT LIKE '<div dir="ltr">%</div><hr/><div dir="rtl">%' THEN
      v_problems := v_problems || ' the description HTML is not built and escaped as expected;';
    END IF;
    IF EXISTS (SELECT 1 FROM open_position WHERE id = v_a AND (job_title LIKE '%<%' OR categories <> '{QA}'::job_category[]
               OR work_schedule <> 'Full Time' OR seniority_level <> 'Junior' OR workplace_type IS NOT NULL OR linkedin_required <> 'no')) THEN
      v_problems := v_problems || ' job A fields were not cleaned / mapped as expected;';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM open_position WHERE id = v_b AND job_description_html IS NULL AND apply_link = 'mailto:jobs@example-7f3a.test') THEN
      v_problems := v_problems || ' job B (no processed text, email only) was not saved as expected;';
    END IF;

    -- the same request again: updates, no duplicates
    v_res := public.ingest_jobs(v_token, v_req);
    IF (v_res ->> 'inserted')::int <> 0 OR (v_res ->> 'updated')::int <> 4 THEN
      v_problems := v_problems || ' a repeated request did not update in place: ' || v_res::text || ';';
    END IF;

    -- run 2 sees only A and completes the board: B closes, A stays
    v_res := public.ingest_jobs(v_token, jsonb_build_object('source', 'selfcheck-7f3a', 'run_id', 'r2',
               'jobs', jsonb_build_array(v_job_a), 'completed_boards', jsonb_build_array('jobs.example-7f3a.test/acme')));
    IF (SELECT status FROM open_position WHERE id = v_b) <> 'closed' OR (SELECT status FROM open_position WHERE id = v_a) <> 'pending' THEN
      v_problems := v_problems || ' completing a board did not close only its unseen job: ' || v_res::text || ';';
    END IF;

    -- a completion of a board none of whose jobs was seen closes nothing
    UPDATE open_position SET status = 'pending', closed_at = NULL, ingest_closed_at = NULL WHERE id = v_b;
    v_res := public.ingest_jobs(v_token, jsonb_build_object('source', 'selfcheck-7f3a', 'run_id', 'r3', 'jobs', '[]'::jsonb,
               'completed_boards', jsonb_build_array('jobs.example-7f3a.test/acme')));
    IF (SELECT count(*) FROM open_position WHERE id IN (v_a, v_b) AND status = 'pending') <> 2 THEN
      v_problems := v_problems || ' an empty completion closed jobs;';
    END IF;

    -- a member who is not an admin cannot review; an admin approves A
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin, 'role', 'authenticated', 'app_metadata', json_build_object('is_admin', false))::text, true);
    SET LOCAL ROLE authenticated;
    BEGIN
      PERFORM public.review_ingested_job(v_a, 'approved');
      v_problems := v_problems || ' a non-admin could review a job;';
    EXCEPTION WHEN SQLSTATE '42501' THEN NULL;
    END;
    BEGIN
      PERFORM 1 FROM job_ingest_sources LIMIT 1;
      v_problems := v_problems || ' members can read agent tokens;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
      PERFORM public.ingest_jobs(v_token, v_req);
      v_problems := v_problems || ' a signed-in member can call ingest_jobs;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    RESET ROLE;
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin, 'role', 'authenticated', 'app_metadata', json_build_object('is_admin', true))::text, true);
    SET LOCAL ROLE authenticated;
    IF public.review_ingested_job(v_a, 'approved') <> 'open' THEN v_problems := v_problems || ' approving did not publish the job;'; END IF;
    IF public.review_ingested_job(v_b, 'rejected') <> 'removed' THEN v_problems := v_problems || ' rejecting did not remove the job;'; END IF;
    RESET ROLE;
    PERFORM set_config('request.jwt.claims', '', true);

    -- a rejected job seen again stays removed; an approved one stays open
    v_res := public.ingest_jobs(v_token, jsonb_build_object('source', 'selfcheck-7f3a', 'run_id', 'r4', 'jobs', jsonb_build_array(v_job_a, v_job_b)));
    IF (SELECT status FROM open_position WHERE id = v_a) <> 'open' OR (SELECT status FROM open_position WHERE id = v_b) <> 'removed' THEN
      v_problems := v_problems || ' seeing reviewed jobs again changed their review outcome;';
    END IF;

    -- signed-out visitors: no tokens, no reviews
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}', true);
    SET LOCAL ROLE anon;
    BEGIN
      PERFORM 1 FROM job_ingest_sources LIMIT 1;
      v_problems := v_problems || ' signed-out visitors can read agent tokens;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
      PERFORM public.review_ingested_job(v_a, 'rejected');
      v_problems := v_problems || ' signed-out visitors can review jobs;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    RESET ROLE;

    -- regions from the place an agent writes
    IF public.job_ingest_region('Tel Aviv-Yafo') IS DISTINCT FROM 'center'
       OR public.job_ingest_region('Jerusalem (Talpiyot)') IS DISTINCT FROM 'jerusalem'
       OR public.job_ingest_region('Jerusalem / Tel Aviv') IS DISTINCT FROM 'jerusalem'
       OR public.job_ingest_region('Modiin Illit') IS DISTINCT FROM 'jerusalem'
       OR public.job_ingest_region('Modi''in') IS DISTINCT FROM 'center'
       OR public.job_ingest_region('בבני ברק') IS DISTINCT FROM 'center'
       OR public.job_ingest_region('Be''er Sheva') IS DISTINCT FROM 'south'
       OR public.job_ingest_region('Herzliya Pituach, Israel') IS DISTINCT FROM 'sharon'
       OR public.job_ingest_region('Yokneam Illit') IS DISTINCT FROM 'north'
       OR public.job_ingest_region('Tel Aviv District') IS DISTINCT FROM 'center'
       OR public.job_ingest_region('Remote (Israel)') IS DISTINCT FROM 'nationwide'
       OR public.job_ingest_region('Lodz, Poland') IS NOT NULL
       OR public.job_ingest_region('Israel') IS NOT NULL
       OR public.job_ingest_region(NULL) IS NOT NULL THEN
      v_problems := v_problems || ' a place was given the wrong region;';
    END IF;
    IF (SELECT location_region FROM open_position WHERE id = v_f) IS DISTINCT FROM 'jerusalem' THEN
      v_problems := v_problems || ' an ingested job did not get its region;';
    END IF;

    -- intake sessions: sign in with the password, send with the session, sign out
    UPDATE job_ingest_sources SET password_hash = encode(sha256(convert_to('selfcheck-password-7f3a-long-enough', 'UTF8')), 'hex')
    WHERE source = 'selfcheck-7f3a';
    INSERT INTO job_ingest_sources (source, token_hash) VALUES ('selfcheck-other-7f3a', repeat('0', 64));
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}', true);
    SET LOCAL ROLE anon;
    BEGIN
      PERFORM public.job_intake_login('selfcheck-7f3a', 'wrong-password-but-long-enough');
      v_problems := v_problems || ' a wrong intake password was accepted;';
    EXCEPTION WHEN SQLSTATE '28000' THEN NULL;
    END;
    v_session := public.job_intake_login('selfcheck-7f3a', 'selfcheck-password-7f3a-long-enough');
    v_res := public.ingest_jobs(v_session ->> 'token', jsonb_build_object('source', 'selfcheck-7f3a', 'run_id', 's1', 'jobs', jsonb_build_array(v_job_f)));
    IF (v_res ->> 'updated')::int <> 1 THEN v_problems := v_problems || ' an intake session could not send jobs;'; END IF;
    BEGIN
      PERFORM public.ingest_jobs(v_session ->> 'token', jsonb_build_object('source', 'selfcheck-other-7f3a', 'run_id', 's1', 'jobs', '[]'::jsonb));
      v_problems := v_problems || ' an intake session could send for another source;';
    EXCEPTION WHEN SQLSTATE '28000' THEN NULL;
    END;
    BEGIN
      PERFORM 1 FROM job_ingest_sessions LIMIT 1;
      v_problems := v_problems || ' signed-out visitors can read intake sessions;';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    PERFORM public.job_intake_logout(v_session ->> 'token');
    BEGIN
      PERFORM public.ingest_jobs(v_session ->> 'token', jsonb_build_object('source', 'selfcheck-7f3a', 'run_id', 's2', 'jobs', '[]'::jsonb));
      v_problems := v_problems || ' a signed-out intake session still works;';
    EXCEPTION WHEN SQLSTATE '28000' THEN NULL;
    END;
    RESET ROLE;
    -- a session unused for over 30 days has expired
    v_session := public.job_intake_login('selfcheck-7f3a', 'selfcheck-password-7f3a-long-enough');
    UPDATE job_ingest_sessions SET last_used_at = now() - interval '31 days'
    WHERE token_hash = encode(sha256(convert_to(v_session ->> 'token', 'UTF8')), 'hex');
    BEGIN
      PERFORM public.ingest_jobs(v_session ->> 'token', jsonb_build_object('source', 'selfcheck-7f3a', 'run_id', 's3', 'jobs', '[]'::jsonb));
      v_problems := v_problems || ' an expired intake session still works;';
    EXCEPTION WHEN SQLSTATE '28000' THEN NULL;
    END;
    PERFORM set_config('request.jwt.claims', '', true);

    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'undo the test rows';
  EXCEPTION
    WHEN SQLSTATE 'P0002' THEN RESET ROLE;   -- every test row above is undone here
    WHEN OTHERS THEN RESET ROLE; v_problems := v_problems || ' a check stopped unexpectedly: ' || SQLERRM || ';';
  END;
  PERFORM set_config('request.jwt.claims', '', true);

  SELECT count(*) INTO v_n FROM open_position;
  IF v_n <> v_before THEN v_problems := v_problems || format(' the number of jobs changed (%s → %s): test rows were left behind;', v_before, v_n); END IF;
  IF EXISTS (SELECT 1 FROM job_ingest_sources WHERE source = 'selfcheck-7f3a') THEN v_problems := v_problems || ' the test agent was left behind;'; END IF;
  IF EXISTS (SELECT 1 FROM open_position WHERE ingest_source IS NOT NULL AND status NOT IN ('open', 'closed', 'removed', 'pending', 'stale')) THEN
    v_problems := v_problems || ' an ingested job has an unknown status;';
  END IF;

  IF v_problems <> '' THEN
    RAISE EXCEPTION 'NOTHING WAS CHANGED — a check failed:%', v_problems;
  END IF;
  RAISE NOTICE 'All checks passed: % existing jobs untouched; agents write only through ingest_jobs with their token, new jobs wait for review, descriptions are built and escaped here, completion closes per board only.', v_before;
END $$;

COMMIT;
