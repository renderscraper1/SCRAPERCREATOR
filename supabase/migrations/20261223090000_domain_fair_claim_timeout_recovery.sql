SET lock_timeout = '1500ms';
SET statement_timeout = '60s';

-- Category claims: reduce each queue to one candidate per domain with ordered
-- index scans, instead of issuing two lateral index probes for every eligible
-- domain before applying the very small batch LIMIT.
CREATE OR REPLACE FUNCTION public.claim_site_category_pages(p_limit integer DEFAULT 2)
RETURNS SETOF public.site_category_pages
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  WITH pending_candidates AS MATERIALIZED (
    SELECT DISTINCT ON (p.domain)
      p.id, p.domain, p.next_attempt_at, p.created_at
    FROM public.site_category_pages p
    WHERE p.status = 'pending'
      AND p.next_attempt_at <= now()
      AND p.attempts < p.max_attempts
    ORDER BY p.domain, p.next_attempt_at, p.created_at, p.id
  ),
  expired_candidates AS MATERIALIZED (
    SELECT DISTINCT ON (p.domain)
      p.id, p.domain, p.next_attempt_at, p.created_at
    FROM public.site_category_pages p
    WHERE p.status = 'processing'
      AND p.locked_at < now() - interval '15 minutes'
      AND p.attempts < p.max_attempts
    ORDER BY p.domain, p.next_attempt_at, p.created_at, p.id
  ),
  eligible_candidates AS MATERIALIZED (
    SELECT * FROM pending_candidates
    UNION ALL
    SELECT * FROM expired_candidates
  ),
  active_domains AS MATERIALIZED (
    SELECT DISTINCT p.domain
    FROM public.site_category_pages p
    WHERE p.status = 'processing'
      AND p.locked_at >= now() - interval '15 minutes'
  ),
  one_per_domain AS MATERIALIZED (
    -- If a domain has both a pending row and an expired lease, retain the
    -- earliest next_attempt_at / created_at / id, matching previous semantics.
    SELECT DISTINCT ON (candidate.domain)
      candidate.id,
      candidate.domain,
      candidate.next_attempt_at,
      candidate.created_at
    FROM eligible_candidates candidate
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains active
      WHERE active.domain = candidate.domain
    )
    ORDER BY
      candidate.domain,
      candidate.next_attempt_at,
      candidate.created_at,
      candidate.id
  ),
  picked AS MATERIALIZED (
    SELECT p.id, chosen.domain
    FROM public.site_category_pages p
    JOIN one_per_domain chosen
      ON chosen.id = p.id
    LEFT JOIN private.site_category_domain_claim_activity activity
      ON activity.domain = chosen.domain
    ORDER BY
      coalesce(activity.last_claimed_at, '-infinity'::timestamptz),
      chosen.next_attempt_at,
      chosen.created_at,
      chosen.domain,
      chosen.id
    FOR UPDATE OF p SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  ),
  updated AS (
    UPDATE public.site_category_pages p
    SET status = 'processing',
        attempts = p.attempts + 1,
        locked_at = now(),
        updated_at = now()
    FROM picked
    WHERE p.id = picked.id
    RETURNING p.*
  ),
  activity_write AS (
    INSERT INTO private.site_category_domain_claim_activity(domain, last_claimed_at)
    SELECT DISTINCT u.domain, now()
    FROM updated u
    ON CONFLICT (domain) DO UPDATE
      SET last_claimed_at = excluded.last_claimed_at
    RETURNING domain
  )
  SELECT updated.*
  FROM updated
  CROSS JOIN (SELECT count(*) FROM activity_write) activity_written;
END;
$function$;

COMMENT ON FUNCTION public.claim_site_category_pages(integer) IS
  'Domain-fair category-page claims. Reduces pending and expired queues with ordered DISTINCT ON scans, excludes live leases, keeps one candidate per domain, maintains least-recently-claimed fairness and SKIP LOCKED, and avoids N domains x lateral index probes.';

-- Product claims: recover stale leases in a bounded, non-blocking batch.
-- A skipped stale row remains processing and is included in active_domains
-- below, preventing a sibling from the same domain being claimed meanwhile.
CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  WITH stale_leases AS MATERIALIZED (
    SELECT q.id
    FROM public.product_extraction_queue q
    WHERE q.status = 'processing'
      AND q.locked_at < now() - interval '10 minutes'
    ORDER BY q.locked_at, q.id
    LIMIT 100
    FOR UPDATE OF q SKIP LOCKED
  )
  UPDATE public.product_extraction_queue q
  SET status = 'pending',
      locked_at = NULL,
      updated_at = now(),
      next_attempt_at = now() + interval '1 minute',
      last_error = coalesce(q.last_error, 'worker_lease_expired')
  FROM stale_leases stale
  WHERE q.id = stale.id;

  RETURN QUERY
  WITH active_domains AS MATERIALIZED (
    -- Include all rows still marked processing, even those whose stale lease
    -- could not be recovered in this bounded pass because another worker held
    -- its row lock. This prevents same-domain overlap.
    SELECT DISTINCT public.product_extraction_queue_domain(q.url) AS domain
    FROM public.product_extraction_queue q
    WHERE q.status = 'processing'
  ),
  pending_candidates AS MATERIALIZED (
    SELECT DISTINCT ON (public.product_extraction_queue_domain(q.url))
      q.id,
      public.product_extraction_queue_domain(q.url) AS domain,
      q.next_attempt_at,
      q.created_at,
      q.last_error
    FROM public.product_extraction_queue q
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
    ORDER BY
      public.product_extraction_queue_domain(q.url),
      CASE WHEN q.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      q.next_attempt_at,
      q.created_at,
      q.id
  ),
  one_per_domain AS MATERIALIZED (
    SELECT candidate.*
    FROM pending_candidates candidate
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains active
      WHERE active.domain = candidate.domain
    )
  ),
  picked AS MATERIALIZED (
    SELECT q.id, candidate.domain
    FROM public.product_extraction_queue q
    JOIN one_per_domain candidate
      ON candidate.id = q.id
    LEFT JOIN private.product_extraction_domain_claim_activity activity
      ON activity.domain = candidate.domain
    ORDER BY
      CASE WHEN candidate.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      coalesce(activity.last_claimed_at, '-infinity'::timestamptz),
      candidate.next_attempt_at,
      candidate.created_at,
      candidate.domain,
      q.id
    FOR UPDATE OF q SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  ),
  updated AS (
    UPDATE public.product_extraction_queue q
    SET status = 'processing',
        attempts = q.attempts + 1,
        locked_at = now(),
        updated_at = now()
    FROM picked
    WHERE q.id = picked.id
    RETURNING q.*
  ),
  activity_write AS (
    INSERT INTO private.product_extraction_domain_claim_activity(domain, last_claimed_at)
    SELECT DISTINCT public.product_extraction_queue_domain(u.url), now()
    FROM updated u
    ON CONFLICT (domain) DO UPDATE
      SET last_claimed_at = excluded.last_claimed_at
    RETURNING domain
  )
  SELECT updated.*
  FROM updated
  CROSS JOIN (SELECT count(*) FROM activity_write) activity_written;
END;
$function$;

COMMENT ON FUNCTION public.claim_product_extraction_jobs(integer) IS
  'Domain-fair product extraction claims with at most 100 stale-lease recoveries per call. Retains skipped stale processing domains as active exclusions, revalidation priority, retry limits, oldest-domain fairness and SKIP LOCKED.';

REVOKE ALL ON FUNCTION public.claim_site_category_pages(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_site_category_pages(integer) TO service_role;
REVOKE ALL ON FUNCTION public.claim_product_extraction_jobs(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_product_extraction_jobs(integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;
