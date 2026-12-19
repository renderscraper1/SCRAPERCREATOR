-- Domain-fair product extraction queue claiming.
-- Each claim takes at most one pending product URL per domain, excludes domains
-- with a live extraction lease, and prioritizes domains with the oldest queue
-- activity. This keeps FIFO hot spots from monopolizing the worker pool.

CREATE OR REPLACE FUNCTION public.product_extraction_queue_domain(p_url text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path TO 'pg_catalog'
AS $function$
  SELECT COALESCE(
    NULLIF(
      regexp_replace(
        lower(split_part(split_part(split_part(coalesce(p_url, ''), '://', 2), '/', 1), ':', 1)),
        '^www[.]',
        ''
      ),
      ''
    ),
    'unknown'
  );
$function$;

CREATE INDEX IF NOT EXISTS product_extraction_queue_domain_ready_idx
  ON public.product_extraction_queue (
    public.product_extraction_queue_domain(url),
    next_attempt_at,
    created_at
  )
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS product_extraction_queue_domain_active_idx
  ON public.product_extraction_queue (
    public.product_extraction_queue_domain(url),
    locked_at
  )
  WHERE status = 'processing';

CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  -- Preserve the existing stale-lease recovery behavior and retry delay.
  UPDATE public.product_extraction_queue
  SET status = 'pending',
      locked_at = NULL,
      updated_at = now(),
      next_attempt_at = now() + interval '1 minute',
      last_error = coalesce(last_error, 'worker_lease_expired')
  WHERE status = 'processing'
    AND locked_at < now() - interval '10 minutes';

  RETURN QUERY
  WITH domain_activity AS MATERIALIZED (
    SELECT
      public.product_extraction_queue_domain(q.url) AS domain,
      max(q.updated_at) AS last_activity
    FROM public.product_extraction_queue q
    GROUP BY public.product_extraction_queue_domain(q.url)
  ),
  ranked AS MATERIALIZED (
    SELECT
      q.id,
      public.product_extraction_queue_domain(q.url) AS domain,
      q.next_attempt_at,
      q.created_at,
      q.last_error,
      row_number() OVER (
        PARTITION BY public.product_extraction_queue_domain(q.url)
        ORDER BY
          CASE WHEN q.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
          q.next_attempt_at,
          q.created_at,
          q.id
      ) AS domain_rank
    FROM public.product_extraction_queue q
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
      AND NOT EXISTS (
        SELECT 1
        FROM public.product_extraction_queue active
        WHERE active.status = 'processing'
          AND active.locked_at >= now() - interval '10 minutes'
          AND public.product_extraction_queue_domain(active.url) =
              public.product_extraction_queue_domain(q.url)
      )
  ),
  picked AS MATERIALIZED (
    SELECT q.id
    FROM public.product_extraction_queue q
    JOIN ranked r
      ON r.id = q.id
     AND r.domain_rank = 1
    JOIN domain_activity activity
      ON activity.domain = r.domain
    ORDER BY
      CASE WHEN q.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      activity.last_activity ASC,
      r.next_attempt_at,
      r.created_at,
      r.domain,
      q.id
    FOR UPDATE OF q SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  )
  UPDATE public.product_extraction_queue q
  SET status = 'processing',
      attempts = q.attempts + 1,
      locked_at = now(),
      updated_at = now()
  FROM picked
  WHERE q.id = picked.id
  RETURNING q.*;
END;
$function$;

COMMENT ON FUNCTION public.claim_product_extraction_jobs(integer) IS
  'Claims at most one product URL per domain per batch, excludes domains with live extraction leases, prioritizes least-recently-updated domains, and preserves revalidation priority, max attempts, stale-lease recovery and SKIP LOCKED concurrency.';

REVOKE ALL ON FUNCTION public.product_extraction_queue_domain(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.product_extraction_queue_domain(text) TO service_role;
REVOKE ALL ON FUNCTION public.claim_product_extraction_jobs(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_product_extraction_jobs(integer) TO service_role;
