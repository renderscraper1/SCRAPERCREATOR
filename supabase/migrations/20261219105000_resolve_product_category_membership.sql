-- Resolve missing product category context only when catalog membership is unique.
-- Exact product URL membership is preferred. A single known category-route suffix is
-- allowed only when it matches the category's own canonical URL slug.
-- Ambiguous products remain unassigned; no category or subcategory is guessed.

CREATE OR REPLACE FUNCTION public.resolve_site_product_category_id(
  p_domain text,
  p_url text
)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_domain text;
  v_url text;
  v_matches uuid[];
BEGIN
  v_domain := regexp_replace(lower(btrim(COALESCE(p_domain, ''))), '^www\.', '');
  v_url := lower(btrim(COALESCE(p_url, '')));
  v_url := regexp_replace(v_url, '[?#].*$', '');
  v_url := regexp_replace(v_url, '/+$', '');
  v_url := regexp_replace(v_url, '^(https?://)www\.', '\1');

  IF v_domain = '' OR v_url = '' THEN
    RETURN NULL;
  END IF;

  -- First pass: exact canonical product URL membership.
  SELECT array_agg(DISTINCT sc.id)
  INTO v_matches
  FROM public.site_categories sc
  CROSS JOIN LATERAL jsonb_array_elements_text(
    CASE
      WHEN jsonb_typeof(sc.signals->'product_url_keys') = 'array'
        THEN sc.signals->'product_url_keys'
      ELSE '[]'::jsonb
    END
  ) AS product_key(value)
  CROSS JOIN LATERAL (
    SELECT regexp_replace(
      regexp_replace(
        regexp_replace(lower(btrim(product_key.value)), '[?#].*$', ''),
        '/+$', ''
      ),
      '^(https?://)www\.', '\1'
    ) AS normalized_key
  ) normalized
  WHERE lower(regexp_replace(sc.domain, '^www\.', '')) = v_domain
    AND normalized.normalized_key = v_url;

  IF COALESCE(cardinality(v_matches), 0) = 1 THEN
    RETURN v_matches[1];
  ELSIF COALESCE(cardinality(v_matches), 0) > 1 THEN
    RETURN NULL;
  END IF;

  -- Second pass: some catalogs expose product links as /producto/slug/category-slug,
  -- while the canonical product URL is /producto/slug. Accept this only if the suffix
  -- exactly equals the final slug of the category's canonical URL.
  IF v_url !~ '^https?://[^/]+/producto/[^/]+$' THEN
    RETURN NULL;
  END IF;

  SELECT array_agg(DISTINCT sc.id)
  INTO v_matches
  FROM public.site_categories sc
  CROSS JOIN LATERAL jsonb_array_elements_text(
    CASE
      WHEN jsonb_typeof(sc.signals->'product_url_keys') = 'array'
        THEN sc.signals->'product_url_keys'
      ELSE '[]'::jsonb
    END
  ) AS product_key(value)
  CROSS JOIN LATERAL (
    SELECT regexp_replace(
      regexp_replace(
        regexp_replace(lower(btrim(product_key.value)), '[?#].*$', ''),
        '/+$', ''
      ),
      '^(https?://)www\.', '\1'
    ) AS normalized_key
  ) normalized
  CROSS JOIN LATERAL (
    SELECT regexp_replace(
      regexp_replace(
        regexp_replace(lower(btrim(sc.canonical_url)), '[?#].*$', ''),
        '/+$', ''
      ),
      '^(https?://)www\.', '\1'
    ) AS normalized_category_url
  ) category_url
  WHERE lower(regexp_replace(sc.domain, '^www\.', '')) = v_domain
    AND normalized.normalized_key ~ '^https?://[^/]+/producto/[^/]+/[^/]+$'
    AND regexp_replace(normalized.normalized_key, '/[^/]+$', '') = v_url
    AND regexp_replace(normalized.normalized_key, '^.*/', '') =
        regexp_replace(category_url.normalized_category_url, '^.*/', '');

  IF COALESCE(cardinality(v_matches), 0) = 1 THEN
    RETURN v_matches[1];
  END IF;

  -- Zero matches or multiple category matches: deliberately return NULL.
  RETURN NULL;
END;
$function$;

COMMENT ON FUNCTION public.resolve_site_product_category_id(text, text) IS
  'Returns a site_categories.id only for a unique exact product_url_keys match or a unique product URL with a matching category-route suffix. Ambiguous matches return NULL.';

REVOKE ALL ON FUNCTION public.resolve_site_product_category_id(text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_site_product_category_id(text, text)
  TO service_role;

-- Backfill only pending extraction jobs. Completed history and currently-processing
-- jobs are not rewritten; product_extractions rows are never changed by this migration.
WITH resolved AS (
  SELECT
    q.id,
    public.resolve_site_product_category_id(
      lower(regexp_replace(split_part(q.url, '/', 3), '^www\\.', '')),
      q.url
    ) AS category_id
  FROM public.product_extraction_queue q
  WHERE q.status = 'pending'
    AND q.category_id IS NULL
)
UPDATE public.product_extraction_queue q
SET category_id = resolved.category_id,
    updated_at = now()
FROM resolved
WHERE q.id = resolved.id
  AND resolved.category_id IS NOT NULL;

-- Future candidate admission keeps the existing source-page join as first priority,
-- and falls back to catalog product membership only when that mapping is unique.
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
  PERFORM pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));

  SELECT count(*)::integer INTO active_backlog
  FROM public.product_extraction_queue
  WHERE status IN ('pending','processing');

  capacity := greatest(0, least(
    coalesce(p_limit,100),
    greatest(0,coalesce(p_backlog_limit,1000)-active_backlog)
  ));
  IF capacity <= 0 THEN RETURN 0; END IF;

  WITH picked AS MATERIALIZED (
    SELECT
      c.id,
      c.url,
      c.domain,
      c.discovered_from,
      coalesce(
        p.category_id,
        public.resolve_site_product_category_id(c.domain, c.url)
      ) AS category_id
    FROM public.site_crawl_candidates c
    LEFT JOIN public.site_category_pages p
      ON p.domain = c.domain
     AND p.page_url = c.discovered_from
    WHERE c.candidate_type='product'
      AND c.status='pending'
    ORDER BY c.first_seen_at,c.id
    FOR UPDATE OF c SKIP LOCKED
    LIMIT capacity
  ),
  inserted AS (
    INSERT INTO public.product_extraction_queue(
      url,discovered_from,category_id,status,attempts,max_attempts,
      next_attempt_at,locked_at,last_error,updated_at
    )
    SELECT
      p.url,p.discovered_from,p.category_id,'pending',0,5,now(),null,null,now()
    FROM picked p
    ON CONFLICT(url) DO UPDATE
      SET discovered_from = coalesce(public.product_extraction_queue.discovered_from, excluded.discovered_from),
          category_id = coalesce(public.product_extraction_queue.category_id, excluded.category_id),
          updated_at = now()
      WHERE public.product_extraction_queue.discovered_from IS NULL
         OR (public.product_extraction_queue.category_id IS NULL AND excluded.category_id IS NOT NULL)
    RETURNING url
  ),
  marked AS (
    UPDATE public.site_crawl_candidates c
    SET status='queued',last_seen_at=now()
    WHERE c.id IN (SELECT id FROM picked)
      AND (
        c.url IN (SELECT url FROM inserted)
        OR EXISTS(SELECT 1 FROM public.product_extraction_queue q WHERE q.url=c.url)
      )
    RETURNING c.id
  )
  SELECT count(*)::integer INTO admitted FROM inserted;

  RETURN admitted;
END;
$function$;
