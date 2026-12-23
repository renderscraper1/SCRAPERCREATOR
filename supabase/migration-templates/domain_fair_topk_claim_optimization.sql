SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

-- Replace full-row ranking of every eligible queue item with a domain-first
-- candidate set and at most two index-backed lookups per domain.

CREATE OR REPLACE FUNCTION public.claim_site_category_pages(p_limit integer DEFAULT 2)
RETURNS SETOF public.site_category_pages
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  WITH candidate_domains AS MATERIALIZED (
    -- Both branches are backed by their status-specific domain indexes.
    SELECT p.domain
    FROM public.site_category_pages p
    WHERE p.status = 'pending'
      AND p.next_attempt_at <= now()
      AND p.attempts < p.max_attempts

    UNION

    SELECT p.domain
    FROM public.site_category_pages p
    WHERE p.status = 'processing'
      AND p.locked_at < now() - interval '15 minutes'
      AND p.attempts < p.max_attempts
  ),
  active_domains AS MATERIALIZED (
    SELECT DISTINCT p.domain
    FROM public.site_category_pages p
    WHERE p.status = 'processing'
      AND p.locked_at >= now() - interval '15 minutes'
  ),
  eligible_domains AS MATERIALIZED (
    SELECT d.domain
    FROM candidate_domains d
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains a
      WHERE a.domain = d.domain
    )
  ),
  one_per_domain AS MATERIALIZED (
    -- The pending and stale branches each seek at most one row through their
    -- partial per-domain indexes. The final two-row comparison preserves the
    -- original "earliest next_attempt_at, created_at, id" choice.
    SELECT d.domain, candidate.id, candidate.next_attempt_at, candidate.created_at
    FROM eligible_domains d
    CROSS JOIN LATERAL (
      SELECT choices.id, choices.next_attempt_at, choices.created_at
      FROM (
        (
          SELECT p.id, p.next_attempt_at, p.created_at
          FROM public.site_category_pages p
          WHERE p.domain = d.domain
            AND p.status = 'pending'
            AND p.next_attempt_at <= now()
            AND p.attempts < p.max_attempts
          ORDER BY p.next_attempt_at, p.created_at, p.id
          LIMIT 1
        )
        UNION ALL
        (
          SELECT p.id, p.next_attempt_at, p.created_at
          FROM public.site_category_pages p
          WHERE p.domain = d.domain
            AND p.status = 'processing'
            AND p.locked_at < now() - interval '15 minutes'
            AND p.attempts < p.max_attempts
          ORDER BY p.next_attempt_at, p.created_at, p.id
          LIMIT 1
        )
      ) choices
      ORDER BY choices.next_attempt_at, choices.created_at, choices.id
      LIMIT 1
    ) candidate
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
  'Domain-fair category-page claims using a domain-first candidate set and index-backed per-domain top-1 seeks. Preserves one page per domain, live-lease exclusion, stale-lease recovery, oldest-domain fairness and SKIP LOCKED.';

CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  -- The lock-time partial index bounds stale-lease recovery to expired leases.
  UPDATE public.product_extraction_queue
  SET status = 'pending',
      locked_at = NULL,
      updated_at = now(),
      next_attempt_at = now() + interval '1 minute',
      last_error = coalesce(last_error, 'worker_lease_expired')
  WHERE status = 'processing'
    AND locked_at < now() - interval '10 minutes';

  RETURN QUERY
  WITH active_domains AS MATERIALIZED (
    SELECT DISTINCT public.product_extraction_queue_domain(q.url) AS domain
    FROM public.product_extraction_queue q
    WHERE q.status = 'processing'
      AND q.locked_at >= now() - interval '10 minutes'
  ),
  candidate_domains AS MATERIALIZED (
    -- The domain expression is the leading key of the pending-ready index.
    SELECT DISTINCT public.product_extraction_queue_domain(q.url) AS domain
    FROM public.product_extraction_queue q
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
  ),
  eligible_domains AS MATERIALIZED (
    SELECT d.domain
    FROM candidate_domains d
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains a
      WHERE a.domain = d.domain
    )
  ),
  one_per_domain AS MATERIALIZED (
    -- Select the best revalidation candidate and best ordinary candidate
    -- independently through the per-domain ready index, then compare at most
    -- two rows. This preserves the original GTIN revalidation priority.
    SELECT d.domain, candidate.id, candidate.next_attempt_at,
           candidate.created_at, candidate.last_error
    FROM eligible_domains d
    CROSS JOIN LATERAL (
      SELECT choices.id, choices.next_attempt_at, choices.created_at, choices.last_error
      FROM (
        (
          SELECT q.id, q.next_attempt_at, q.created_at, q.last_error
          FROM public.product_extraction_queue q
          WHERE q.status = 'pending'
            AND q.next_attempt_at <= now()
            AND q.attempts < q.max_attempts
            AND public.product_extraction_queue_domain(q.url) = d.domain
            AND q.last_error LIKE 'revalidate_gtin_%'
          ORDER BY q.next_attempt_at, q.created_at, q.id
          LIMIT 1
        )
        UNION ALL
        (
          SELECT q.id, q.next_attempt_at, q.created_at, q.last_error
          FROM public.product_extraction_queue q
          WHERE q.status = 'pending'
            AND q.next_attempt_at <= now()
            AND q.attempts < q.max_attempts
            AND public.product_extraction_queue_domain(q.url) = d.domain
            AND (q.last_error IS NULL OR q.last_error NOT LIKE 'revalidate_gtin_%')
          ORDER BY q.next_attempt_at, q.created_at, q.id
          LIMIT 1
        )
      ) choices
      ORDER BY
        CASE WHEN choices.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
        choices.next_attempt_at,
        choices.created_at,
        choices.id
      LIMIT 1
    ) candidate
  ),
  picked AS MATERIALIZED (
    SELECT q.id, r.domain
    FROM public.product_extraction_queue q
    JOIN one_per_domain r
      ON r.id = q.id
    LEFT JOIN private.product_extraction_domain_claim_activity activity
      ON activity.domain = r.domain
    ORDER BY
      CASE WHEN r.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      coalesce(activity.last_claimed_at, '-infinity'::timestamptz),
      r.next_attempt_at,
      r.created_at,
      r.domain,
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
  'Domain-fair product extraction claims using indexed per-domain top-1 seeks. Preserves revalidation priority, active-domain exclusion, stale-lease recovery, retry limits, oldest-domain fairness and SKIP LOCKED.';

REVOKE ALL ON FUNCTION public.claim_site_category_pages(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_site_category_pages(integer) TO service_role;
REVOKE ALL ON FUNCTION public.claim_product_extraction_jobs(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_product_extraction_jobs(integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;
