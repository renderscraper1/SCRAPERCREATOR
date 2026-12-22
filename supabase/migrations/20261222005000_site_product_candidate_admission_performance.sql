-- Fast, non-blocking admission of discovered product candidates.
-- The global advisory lock still protects the 10k active-queue high-water mark,
-- but contending workers now skip admission instead of waiting for a statement
-- timeout. Candidate selection is index-backed and category resolution happens
-- only after the small candidate batch has been claimed.

CREATE INDEX IF NOT EXISTS site_crawl_candidates_product_pending_admission_idx
  ON public.site_crawl_candidates (first_seen_at, id)
  WHERE candidate_type = 'product'
    AND status = 'pending';

CREATE INDEX IF NOT EXISTS site_category_pages_domain_page_url_admission_idx
  ON public.site_category_pages (domain, page_url)
  INCLUDE (category_id);

CREATE OR REPLACE FUNCTION public.admit_site_product_candidates(
  p_limit integer DEFAULT 100,
  p_backlog_limit integer DEFAULT 1000
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  active_backlog integer := 0;
  capacity integer := 0;
  admitted integer := 0;
BEGIN
  -- Only one worker calculates capacity and admits candidates at a time.
  -- Other workers must not queue behind the global lock: they can still claim
  -- and extract URLs that are already in product_extraction_queue.
  IF NOT pg_try_advisory_xact_lock(
    hashtextextended('site_product_candidate_admission', 0)
  ) THEN
    RETURN 0;
  END IF;

  SELECT count(*)::integer
  INTO active_backlog
  FROM public.product_extraction_queue
  WHERE status IN ('pending', 'processing');

  capacity := greatest(0, least(
    coalesce(p_limit, 100),
    greatest(0, coalesce(p_backlog_limit, 1000) - active_backlog)
  ));

  IF capacity <= 0 THEN
    RETURN 0;
  END IF;

  -- First lock and select only the IDs needed for this batch. The partial
  -- (first_seen_at, id) index avoids sorting/scanning the full pending corpus.
  WITH picked_ids AS MATERIALIZED (
    SELECT c.id
    FROM public.site_crawl_candidates c
    WHERE c.candidate_type = 'product'
      AND c.status = 'pending'
    ORDER BY c.first_seen_at, c.id
    FOR UPDATE OF c SKIP LOCKED
    LIMIT capacity
  ),
  -- Resolve page/category context only for the already-limited rows. The
  -- composite page index makes each source-page lookup a small indexed probe.
  picked AS MATERIALIZED (
    SELECT
      c.id,
      c.url,
      c.domain,
      c.discovered_from,
      p.category_id AS source_category_id
    FROM picked_ids selected
    JOIN public.site_crawl_candidates c
      ON c.id = selected.id
    LEFT JOIN public.site_category_pages p
      ON p.domain = c.domain
     AND p.page_url = c.discovered_from
  ),
  inserted AS (
    INSERT INTO public.product_extraction_queue(
      url,
      discovered_from,
      category_id,
      status,
      attempts,
      max_attempts,
      next_attempt_at,
      locked_at,
      last_error,
      updated_at
    )
    SELECT
      p.url,
      p.discovered_from,
      coalesce(
        p.source_category_id,
        public.resolve_site_product_category_id(p.domain, p.url)
      ),
      'pending',
      0,
      5,
      now(),
      null,
      null,
      now()
    FROM picked p
    ON CONFLICT (url) DO UPDATE
      SET discovered_from = coalesce(
            public.product_extraction_queue.discovered_from,
            excluded.discovered_from
          ),
          category_id = coalesce(
            public.product_extraction_queue.category_id,
            excluded.category_id
          ),
          updated_at = now()
      WHERE public.product_extraction_queue.discovered_from IS NULL
         OR (
           public.product_extraction_queue.category_id IS NULL
           AND excluded.category_id IS NOT NULL
         )
    RETURNING url
  ),
  marked AS (
    UPDATE public.site_crawl_candidates c
    SET status = 'queued',
        last_seen_at = now()
    WHERE c.id IN (SELECT id FROM picked)
      AND (
        c.url IN (SELECT url FROM inserted)
        OR EXISTS (
          SELECT 1
          FROM public.product_extraction_queue q
          WHERE q.url = c.url
        )
      )
    RETURNING c.id
  )
  SELECT count(*)::integer
  INTO admitted
  FROM inserted;

  RETURN admitted;
END;
$function$;

COMMENT ON FUNCTION public.admit_site_product_candidates(integer, integer) IS
  'Non-blocking, bounded product-candidate admission. Uses a partial ordered candidate index, resolves category context only for the selected batch, preserves source-page category precedence, and enforces the active extraction backlog high-water mark. A contending worker returns zero immediately and may continue claiming already-admitted work.';

REVOKE ALL ON FUNCTION public.admit_site_product_candidates(integer, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admit_site_product_candidates(integer, integer)
  TO service_role;
