-- ============================================================
-- UNDO add_job_ingest_safe.sql.
-- BEFORE running: undeploy the ingest-jobs function, and deploy the API and the site without
-- the review screen (they call the functions removed here).
--
-- What happens to data:
--   * every ingested job (ingest_source set) is DELETED, with its reviews and any trackers
--     pointing at it — without this migration nothing could keep them current
--   * all other jobs are untouched
--   * the five added categories (DevOps, Cyber, IT, Hardware, UX/UI) STAY in the job_category
--     enum: Postgres can't drop an enum value. They are harmless if unused; jobs that a company
--     tagged with one keep it.
-- ============================================================
BEGIN;

DROP FUNCTION IF EXISTS public.review_ingested_job(bigint, text);
DROP FUNCTION IF EXISTS public.job_intake_logout(text);
DROP FUNCTION IF EXISTS public.job_intake_login(text, text);
DROP FUNCTION IF EXISTS public.ingest_jobs(text, jsonb);
DROP FUNCTION IF EXISTS public.job_ingest_facts_html(text, text, text, text, text, text, text, smallint, smallint, text[], date, text, text);
DROP FUNCTION IF EXISTS public.job_ingest_html(jsonb);
DROP FUNCTION IF EXISTS public.job_ingest_region(text);
DROP FUNCTION IF EXISTS public.job_ingest_section(jsonb, text);
DROP FUNCTION IF EXISTS public.job_ingest_years(jsonb);
DROP FUNCTION IF EXISTS public.job_ingest_date(jsonb);
DROP FUNCTION IF EXISTS public.job_ingest_url(jsonb);
DROP FUNCTION IF EXISTS public.job_ingest_board(text);
DROP FUNCTION IF EXISTS public.job_ingest_esc(text);
DROP FUNCTION IF EXISTS public.job_ingest_line(jsonb);
DROP FUNCTION IF EXISTS public.job_ingest_plain(jsonb);

DROP TABLE IF EXISTS public.job_ingest_reviews;
DROP TABLE IF EXISTS public.job_ingest_full_boards;
DROP TABLE IF EXISTS public.job_ingest_sessions;
DROP TABLE IF EXISTS public.job_ingest_sources;

DELETE FROM public.open_position WHERE ingest_source IS NOT NULL;

DROP INDEX IF EXISTS public.idx_open_position_ingest_status;
DROP INDEX IF EXISTS public.open_position_ingest_key;
DROP SEQUENCE IF EXISTS public.job_ingest_job_id_seq;

ALTER TABLE public.open_position
  DROP COLUMN IF EXISTS ingest_source,
  DROP COLUMN IF EXISTS ingest_board,
  DROP COLUMN IF EXISTS ingest_external_id,
  DROP COLUMN IF EXISTS ingest_run_id,
  DROP COLUMN IF EXISTS last_seen_at,
  DROP COLUMN IF EXISTS ingest_closed_at,
  DROP COLUMN IF EXISTS listing_url,
  DROP COLUMN IF EXISTS workplace_type,
  DROP COLUMN IF EXISTS experience_min_years,
  DROP COLUMN IF EXISTS experience_max_years,
  DROP COLUMN IF EXISTS linkedin_required,
  DROP COLUMN IF EXISTS tender_number,
  DROP COLUMN IF EXISTS apply_email,
  DROP COLUMN IF EXISTS application_deadline,
  DROP COLUMN IF EXISTS application_notes,
  DROP COLUMN IF EXISTS skills,
  DROP COLUMN IF EXISTS ingest_mode;

ALTER TABLE public.open_position DROP CONSTRAINT IF EXISTS open_position_status_check;
ALTER TABLE public.open_position ADD CONSTRAINT open_position_status_check CHECK (status IN ('open', 'closed', 'removed'));

COMMIT;
