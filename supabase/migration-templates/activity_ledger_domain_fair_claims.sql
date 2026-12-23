SET lock_timeout = '1500ms';
SET statement_timeout = '60s';

-- Keep the activity ledgers as a complete, rotating directory of domains.
-- last_claimed_at preserves fairness; last_probed_at rotates bounded batches
-- so domains with no ready work do not starve later domains.
ALTER TABLE private.site_category_domain_claim_activity
  ADD COLUMN IF NOT EXISTS last_probed_at timestamptz;

ALTER TABLE private.product_extraction_domain_claim_activity
  ADD COLUMN IF NOT EXISTS last_probed_at timestamptz;

CREATE INDEX IF NOT EXISTS site_category_domain_claim_probe_idx
  ON private.site_category_domain_claim_activity
  (last_probed_at ASC NULLS FIRST, last_claimed_at, domain);

CREATE INDEX IF NOT EXISTS product_extraction_domain_claim_probe_idx
  ON private.product_extraction_domain_claim_activity
  (last_probed_at ASC NULLS FIRST, last_claimed_at, domain);

-- Register categories as they enter the queue. A statement-level transition
-- table deduplicates domains for large catalog batches.
CREATE OR REPLACE FUNCTION private.register_site_category_claim_domains()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'private'
AS $function$
BEGIN
  INSERT INTO private.site_category_domain_claim_activity(domain, last_claimed_at)
  SELECT DISTINCT
    lower(regexp_replace(btrim(rows.domain), '^www[.]', '')),
    '-infinity'::timestamptz
  FROM new_rows AS rows
  WHERE nullif(btrim(rows.domain), '') IS NOT NULL
  ON CONFLICT (domain) DO NOTHING;

  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS site_category_pages_register_claim_domains_trg
  ON public.site_category_pages;

CREATE TRIGGER site_category_pages_register_claim_domains_trg
AFTER INSERT ON public.site_category_pages
REFERENCING NEW TABLE AS new_rows
FOR EACH STATEMENT
EXECUTE FUNCTION private.register_site_category_claim_domains();

-- Register product-queue domains on bulk inserts. The URL-to-domain helper
-- applies the same host normalization used by the extractor's claim index.
CREATE OR REPLACE FUNCTION private.register_product_extraction_claim_domains()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'private'
AS $function$
BEGIN
  INSERT INTO private.product_extraction_domain_claim_activity(domain, last_claimed_at)
  SELECT DISTINCT
    public.product_extraction_queue_domain(rows.url),
    '-infinity'::timestamptz
  FROM new_rows AS rows
  WHERE nullif(rows.url, '') IS NOT NULL
  ON CONFLICT (domain) DO NOTHING;

  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS product_extraction_queue_register_claim_domains_trg
  ON public.product_extraction_queue;

CREATE TRIGGER product_extraction_queue_register_claim_domains_trg
AFTER INSERT ON public.product_extraction_queue
REFERENCING NEW TABLE AS new_rows
FOR EACH STATEMENT
EXECUTE FUNCTION private.register_product_extraction_claim_domains();

-- Existing store profiles provide a compact seed for domains discovered
-- before the registry triggers existed. New queue inserts are covered above.
INSERT INTO private.site_category_domain_claim_activity(domain, last_claimed_at)
SELECT DISTINCT
  lower(regexp_replace(btrim(sp.domain), '^www[.]', '')),
  '-infinity'::timestamptz
FROM public.site_profiles sp
WHERE nullif(btrim(sp.domain), '') IS NOT NULL
ON CONFLICT (domain) DO NOTHING;

INSERT INTO private.product_extraction_domain_claim_activity(domain, last_claimed_at)
SELECT DISTINCT
  lower(regexp_replace(btrim(sp.domain), '^www[.]', '')),
  '-infinity'::timestamptz
FROM public.site_profiles sp
WHERE nullif(btrim(sp.domain), '') IS NOT NULL
ON CONFLICT (domain) DO NOTHING;

CREATE OR REPLACE FUNCTION public.claim_site_category_pages(p_limit integer DEFAULT 2)
RETURNS SETOF public.site_category_pages
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  WITH domain_batch AS MATERIALIZED (
    SELECT d.domain
    FROM private.site_category_domain_claim_activity d
    ORDER BY
      d.last_probed_at ASC NULLS FIRST,
      d.last_claimed_at,
      d.domain
    LIMIT greatest(250, least(coalesce(p_limit, 2) * 50, 500))
    FOR UPDATE OF d SKIP LOCKED
  ),
  probed_domains AS (
    UPDATE private.site_category_domain_claim_activity d
    SET last_probed_at = clock_timestamp()
    FROM domain_batch batch
    WHERE d.domain = batch.domain
    RETURNING d.domain, d.last_claimed_at
  ),
  one_per_domain AS MATERIALIZED (
    SELECT
      d.domain,
      d.last_claimed_at,
      candidate.id,
      candidate.next_attempt_at,
      candidate.created_at
    FROM probed_domains d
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
    WHERE NOT EXISTS (
      SELECT 1
      FROM public.site_category_pages live
      WHERE live.domain = d.domain
        AND live.status = 'processing'
        AND live.locked_at >= now() - interval '15 minutes'
    )
  ),
  picked AS MATERIALIZED (
    SELECT p.id, chosen.domain
    FROM public.site_category_pages p
    JOIN one_per_domain chosen
      ON chosen.id = p.id
    ORDER BY
      chosen.last_claimed_at,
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
  'Domain-fair category claims from a rotating 250-domain indexed directory batch. Statement-level queue triggers register new domains; no full pending-queue DISTINCT scan is needed. Preserves live-lease exclusion, stale-lease recovery, least-recently-claimed fairness and SKIP LOCKED.';

CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  -- Recover stale work in a bounded, non-blocking batch. Any stale row not
  -- recovered because another transaction holds it remains processing and
  -- therefore continues to block siblings from the same domain below.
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
  WITH domain_batch AS MATERIALIZED (
    SELECT d.domain
    FROM private.product_extraction_domain_claim_activity d
    ORDER BY
      d.last_probed_at ASC NULLS FIRST,
      d.last_claimed_at,
      d.domain
    LIMIT greatest(250, least(coalesce(p_limit, 2) * 50, 500))
    FOR UPDATE OF d SKIP LOCKED
  ),
  probed_domains AS (
    UPDATE private.product_extraction_domain_claim_activity d
    SET last_probed_at = clock_timestamp()
    FROM domain_batch batch
    WHERE d.domain = batch.domain
    RETURNING d.domain, d.last_claimed_at
  ),
  domain_candidates AS MATERIALIZED (
    SELECT
      d.domain,
      d.last_claimed_at,
      candidate.id,
      candidate.next_attempt_at,
      candidate.created_at,
      candidate.last_error
    FROM probed_domains d
    CROSS JOIN LATERAL (
      SELECT q.id, q.next_attempt_at, q.created_at, q.last_error
      FROM public.product_extraction_queue q
      WHERE public.product_extraction_queue_domain(q.url) = d.domain
        AND q.status = 'pending'
        AND q.next_attempt_at <= now()
        AND q.attempts < q.max_attempts
      ORDER BY
        CASE WHEN q.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
        q.next_attempt_at,
        q.created_at,
        q.id
      LIMIT 1
    ) candidate
    WHERE NOT EXISTS (
      SELECT 1
      FROM public.product_extraction_queue active
      WHERE public.product_extraction_queue_domain(active.url) = d.domain
        AND active.status = 'processing'
    )
  ),
  picked AS MATERIALIZED (
    SELECT q.id, candidate.domain
    FROM public.product_extraction_queue q
    JOIN domain_candidates candidate
      ON candidate.id = q.id
    ORDER BY
      CASE WHEN candidate.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      candidate.last_claimed_at,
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
  'Domain-fair product claims from a rotating 250-domain indexed directory batch, with global revalidation priority within the batch and at most 100 stale-lease recoveries per call. Statement-level queue triggers register new domains; preserves same-domain exclusion, retry limits and SKIP LOCKED.';

REVOKE ALL ON FUNCTION public.claim_site_category_pages(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_site_category_pages(integer) TO service_role;
REVOKE ALL ON FUNCTION public.claim_product_extraction_jobs(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_product_extraction_jobs(integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;
