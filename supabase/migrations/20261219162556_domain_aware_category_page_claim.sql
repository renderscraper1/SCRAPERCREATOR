-- Domain-fair category page claiming.
-- Each batch selects at most one page per domain and gives priority to the
-- domain with the oldest observed update, while preserving lease recovery and
-- row-level SKIP LOCKED behavior.

CREATE OR REPLACE FUNCTION public.claim_site_category_pages(p_limit integer DEFAULT 2)
RETURNS SETOF public.site_category_pages
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  WITH domain_activity AS MATERIALIZED (
    SELECT p.domain, max(p.updated_at) AS last_activity
    FROM public.site_category_pages p
    GROUP BY p.domain
  ),
  ranked AS MATERIALIZED (
    SELECT
      p.id,
      p.domain,
      p.next_attempt_at,
      p.created_at,
      row_number() OVER (
        PARTITION BY p.domain
        ORDER BY p.next_attempt_at, p.created_at, p.id
      ) AS domain_rank
    FROM public.site_category_pages p
    WHERE (
      (p.status = 'pending' AND p.next_attempt_at <= now())
      OR
      (p.status = 'processing' AND p.locked_at < now() - interval '15 minutes')
    )
    AND p.attempts < p.max_attempts
    AND NOT EXISTS (
      SELECT 1
      FROM public.site_category_pages active
      WHERE active.domain = p.domain
        AND active.status = 'processing'
        AND active.locked_at >= now() - interval '15 minutes'
    )
  ),
  picked AS MATERIALIZED (
    SELECT p.id
    FROM public.site_category_pages p
    JOIN ranked r
      ON r.id = p.id
     AND r.domain_rank = 1
    JOIN domain_activity activity
      ON activity.domain = p.domain
    ORDER BY
      activity.last_activity ASC,
      r.next_attempt_at,
      r.created_at,
      p.domain,
      p.id
    FOR UPDATE OF p SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  )
  UPDATE public.site_category_pages p
  SET status = 'processing',
      attempts = p.attempts + 1,
      locked_at = now(),
      updated_at = now()
  FROM picked
  WHERE p.id = picked.id
  RETURNING p.*;
END;
$function$;

COMMENT ON FUNCTION public.claim_site_category_pages(integer) IS
  'Claims at most one eligible category page per domain per batch, prioritizing least-recently-updated domains while retaining stale-lease recovery and SKIP LOCKED concurrency.';

REVOKE ALL ON FUNCTION public.claim_site_category_pages(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_site_category_pages(integer) TO service_role;
