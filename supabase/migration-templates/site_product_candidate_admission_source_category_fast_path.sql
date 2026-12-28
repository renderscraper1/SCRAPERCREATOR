SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

-- Keep product admission independent from the expensive JSONB URL-membership
-- resolver. Only inherit category_id from the validated listing page that
-- discovered the candidate. If that evidence is absent, leave category_id NULL
-- for later extraction/enrichment instead of blocking the hot admission queue.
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
  active_backlog bigint := 0;
  hard_limit integer := 10000;
  capacity integer := 0;
  admitted integer := 0;
  lock_attempt integer;
  lock_acquired boolean := false;
BEGIN
  -- Serialize candidate admission. Queue status triggers maintain the exact
  -- active counter, so this hot path never performs a queue-wide COUNT(*).
  FOR lock_attempt IN 1..20 LOOP
    IF pg_try_advisory_xact_lock(
      hashtextextended('site_product_candidate_admission', 0)
    ) THEN
      lock_acquired := true;
      EXIT;
    END IF;

    IF lock_attempt < 20 THEN
      PERFORM pg_sleep(0.025);
    END IF;
  END LOOP;

  IF NOT lock_acquired THEN
    RETURN 0;
  END IF;

  SELECT state.active_count, state.hard_limit
  INTO active_backlog, hard_limit
  FROM private.product_extraction_queue_backlog_state AS state
  WHERE state.singleton
    AND state.initialized;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction queue backlog counter is missing';
  END IF;

  capacity := greatest(0, least(
    coalesce(p_limit, 100),
    greatest(
      0,
      least(coalesce(p_backlog_limit, 1000), hard_limit)::bigint - active_backlog
    )::integer
  ));

  IF capacity <= 0 THEN
    RETURN 0;
  END IF;

  WITH picked_ids AS MATERIALIZED (
    SELECT c.id
    FROM public.site_crawl_candidates c
    WHERE c.candidate_type = 'product'
      AND c.status = 'pending'
    ORDER BY c.first_seen_at, c.id
    FOR UPDATE OF c SKIP LOCKED
    LIMIT capacity
  ),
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
      p.source_category_id,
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
  'Fast product-candidate admission. Uses the exact transactional active-backlog counter, preserves the fixed 10,000 hard high-water mark and caller lower limit, uses indexed candidate/source-page lookups, and inherits category_id only from a validated source listing page. Missing category context stays NULL for downstream extraction/enrichment; the JSONB category resolver is deliberately excluded from this hot path.';

REVOKE ALL ON FUNCTION public.admit_site_product_candidates(integer, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admit_site_product_candidates(integer, integer)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;