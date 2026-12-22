-- Faster, domain-fair category-page claims.
-- Separate partial indexes let PostgreSQL locate due pending pages and stale
-- processing leases without scanning the entire category-page table.

CREATE INDEX IF NOT EXISTS site_category_pages_pending_domain_ready_idx
  ON public.site_category_pages (domain, next_attempt_at, created_at, id)
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS site_category_pages_processing_domain_lock_idx
  ON public.site_category_pages (domain, locked_at)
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
    -- Use the pending-only partial index for due pages.
    SELECT p.id, p.domain, p.next_attempt_at, p.created_at
    FROM public.site_category_pages p
    WHERE p.status = 'pending'
      AND p.next_attempt_at <= now()
      AND p.attempts < p.max_attempts

    UNION ALL

    -- Recover expired leases separately; processing rows are a much smaller
    -- set and the partial processing index also supports the live-lease test.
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
  domain_activity AS MATERIALIZED (
    SELECT p.domain, max(p.updated_at) AS last_activity
    FROM public.site_category_pages p
    GROUP BY p.domain
  ),
  one_per_domain AS MATERIALIZED (
    -- A live lease excludes every sibling. Otherwise keep the earliest
    -- eligible page for that domain, whether pending or a stale lease.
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
    SELECT p.id
    FROM public.site_category_pages p
    JOIN one_per_domain chosen
      ON chosen.id = p.id
    JOIN domain_activity activity
      ON activity.domain = chosen.domain
    ORDER BY
      activity.last_activity ASC,
      chosen.next_attempt_at,
      chosen.created_at,
      chosen.domain,
      chosen.id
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
  'Index-backed domain-fair category-page claims. Separates due pending pages from expired processing leases, excludes domains with live leases, keeps one eligible page per domain per batch, prioritizes least-recently-updated domains, and preserves SKIP LOCKED concurrency.';

REVOKE ALL ON FUNCTION public.claim_site_category_pages(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_site_category_pages(integer) TO service_role;
