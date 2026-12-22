SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

-- Replace per-claim full-queue domain aggregation with a compact activity ledger.
CREATE SCHEMA IF NOT EXISTS private AUTHORIZATION postgres;
GRANT USAGE ON SCHEMA private TO service_role;
-- Each claim updates one row per selected domain in the same transaction.
-- Unseen domains sort first; previously claimed domains rotate by last_claimed_at.

CREATE TABLE IF NOT EXISTS private.site_category_domain_claim_activity (
  domain text PRIMARY KEY,
  last_claimed_at timestamptz NOT NULL
);
ALTER TABLE private.site_category_domain_claim_activity ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.site_category_domain_claim_activity FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.site_category_domain_claim_activity TO service_role;

CREATE TABLE IF NOT EXISTS private.product_extraction_domain_claim_activity (
  domain text PRIMARY KEY,
  last_claimed_at timestamptz NOT NULL
);
ALTER TABLE private.product_extraction_domain_claim_activity ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.product_extraction_domain_claim_activity FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.product_extraction_domain_claim_activity TO service_role;

-- These partial indexes locate active and expired leases by lock time without
-- scanning the whole queue. Existing (domain, locked_at) indexes still support
-- exact-domain lease exclusion.
CREATE INDEX IF NOT EXISTS site_category_pages_processing_lease_idx
  ON public.site_category_pages (locked_at, domain)
  WHERE status = 'processing';

CREATE INDEX IF NOT EXISTS product_extraction_queue_processing_lease_idx
  ON public.product_extraction_queue (
    locked_at,
    public.product_extraction_queue_domain(url)
  )
  WHERE status = 'processing';

CREATE OR REPLACE FUNCTION public.claim_site_category_pages(p_limit integer DEFAULT 2)
RETURNS SETOF public.site_category_pages
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  WITH eligible AS MATERIALIZED (
    SELECT p.id, p.domain, p.next_attempt_at, p.created_at
    FROM public.site_category_pages p
    WHERE p.status = 'pending'
      AND p.next_attempt_at <= now()
      AND p.attempts < p.max_attempts

    UNION ALL

    SELECT p.id, p.domain, p.next_attempt_at, p.created_at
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
  one_per_domain AS MATERIALIZED (
    SELECT DISTINCT ON (e.domain)
      e.id,
      e.domain,
      e.next_attempt_at,
      e.created_at
    FROM eligible e
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains a
      WHERE a.domain = e.domain
    )
    ORDER BY e.domain, e.next_attempt_at, e.created_at, e.id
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
  'Domain-fair category-page claims using a transactional last-claimed domain ledger. Avoids a full site_category_pages domain-activity aggregation on every worker call; preserves one page per domain, live-lease exclusion, stale-lease recovery and SKIP LOCKED.';

CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  -- Preserve stale-lease recovery and retry delay; the partial lock-time index
  -- makes this scan proportional to processing leases, not the full queue.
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
  pending_candidates AS MATERIALIZED (
    -- Compute the normalized domain once per due pending row. The ready index
    -- bounds this to the pending, due portion of the queue.
    SELECT
      q.id,
      public.product_extraction_queue_domain(q.url) AS domain,
      q.next_attempt_at,
      q.created_at,
      q.last_error
    FROM public.product_extraction_queue q
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
  ),
  ranked AS MATERIALIZED (
    SELECT
      c.id,
      c.domain,
      c.next_attempt_at,
      c.created_at,
      c.last_error,
      row_number() OVER (
        PARTITION BY c.domain
        ORDER BY
          CASE WHEN c.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
          c.next_attempt_at,
          c.created_at,
          c.id
      ) AS domain_rank
    FROM pending_candidates c
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains a
      WHERE a.domain = c.domain
    )
  ),
  picked AS MATERIALIZED (
    SELECT q.id, r.domain
    FROM public.product_extraction_queue q
    JOIN ranked r
      ON r.id = q.id
     AND r.domain_rank = 1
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
  'Domain-fair product extraction claims using a transactional last-claimed domain ledger. Avoids a full product_extraction_queue domain-activity aggregation and repeated per-row domain parsing; preserves revalidation priority, active-domain exclusion, stale-lease recovery, max attempts and SKIP LOCKED.';

REVOKE ALL ON FUNCTION public.claim_site_category_pages(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_site_category_pages(integer) TO service_role;
REVOKE ALL ON FUNCTION public.claim_product_extraction_jobs(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_product_extraction_jobs(integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;
