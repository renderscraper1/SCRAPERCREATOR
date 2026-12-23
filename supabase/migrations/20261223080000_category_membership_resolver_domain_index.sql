-- Narrow product-to-category resolution to a domain before expanding JSON URL keys.
-- The expression index matches the resolver's canonical-domain predicate exactly.
CREATE INDEX IF NOT EXISTS site_categories_normalized_domain_resolver_idx
  ON public.site_categories ((lower(regexp_replace(domain, '^www\\.', ''))));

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
  v_domain := regexp_replace(lower(btrim(COALESCE(p_domain, ''))), '^www\\.', '');
  v_url := lower(btrim(COALESCE(p_url, '')));
  v_url := regexp_replace(v_url, '[?#].*$', '');
  v_url := regexp_replace(v_url, '/+$', '');
  v_url := regexp_replace(v_url, '^(https?://)www\\.', '\\1');

  IF v_domain = '' OR v_url = '' THEN
    RETURN NULL;
  END IF;

  -- Resolve exact product URL membership. Materialize only the current store's
  -- categories before expanding product_url_keys; EXISTS stops after the first
  -- matching key in each category. Keep at most two category IDs because two
  -- matches are sufficient to classify the result as ambiguous.
  WITH domain_categories AS MATERIALIZED (
    SELECT sc.id, sc.signals
    FROM public.site_categories sc
    WHERE lower(regexp_replace(sc.domain, '^www\\.', '')) = v_domain
  )
  SELECT array_agg(matches.id)
  INTO v_matches
  FROM (
    SELECT dc.id
    FROM domain_categories dc
    WHERE EXISTS (
      SELECT 1
      FROM jsonb_array_elements_text(
        CASE
          WHEN jsonb_typeof(dc.signals->'product_url_keys') = 'array'
            THEN dc.signals->'product_url_keys'
          ELSE '[]'::jsonb
        END
      ) AS product_key(value)
      CROSS JOIN LATERAL (
        SELECT regexp_replace(
          regexp_replace(
            regexp_replace(lower(btrim(product_key.value)), '[?#].*$', ''),
            '/+$', ''
          ),
          '^(https?://)www\\.', '\\1'
        ) AS normalized_key
      ) normalized
      WHERE normalized.normalized_key = v_url
    )
    ORDER BY dc.id
    LIMIT 2
  ) matches;

  IF COALESCE(cardinality(v_matches), 0) = 1 THEN
    RETURN v_matches[1];
  ELSIF COALESCE(cardinality(v_matches), 0) > 1 THEN
    RETURN NULL;
  END IF;

  -- Preserve the narrow category-route fallback:
  -- /producto/slug/category-slug maps to /producto/slug only when the suffix
  -- equals the final slug of exactly one category's canonical URL.
  IF v_url !~ '^https?://[^/]+/producto/[^/]+$' THEN
    RETURN NULL;
  END IF;

  WITH domain_categories AS MATERIALIZED (
    SELECT
      sc.id,
      sc.signals,
      regexp_replace(
        regexp_replace(
          regexp_replace(lower(btrim(sc.canonical_url)), '[?#].*$', ''),
          '/+$', ''
        ),
        '^(https?://)www\\.', '\\1'
      ) AS normalized_category_url
    FROM public.site_categories sc
    WHERE lower(regexp_replace(sc.domain, '^www\\.', '')) = v_domain
  )
  SELECT array_agg(matches.id)
  INTO v_matches
  FROM (
    SELECT dc.id
    FROM domain_categories dc
    WHERE EXISTS (
      SELECT 1
      FROM jsonb_array_elements_text(
        CASE
          WHEN jsonb_typeof(dc.signals->'product_url_keys') = 'array'
            THEN dc.signals->'product_url_keys'
          ELSE '[]'::jsonb
        END
      ) AS product_key(value)
      CROSS JOIN LATERAL (
        SELECT regexp_replace(
          regexp_replace(
            regexp_replace(lower(btrim(product_key.value)), '[?#].*$', ''),
            '/+$', ''
          ),
          '^(https?://)www\\.', '\\1'
        ) AS normalized_key
      ) normalized
      WHERE normalized.normalized_key ~ '^https?://[^/]+/producto/[^/]+/[^/]+$'
        AND regexp_replace(normalized.normalized_key, '/[^/]+$', '') = v_url
        AND regexp_replace(normalized.normalized_key, '^.*/', '') =
            regexp_replace(dc.normalized_category_url, '^.*/', '')
    )
    ORDER BY dc.id
    LIMIT 2
  ) matches;

  IF COALESCE(cardinality(v_matches), 0) = 1 THEN
    RETURN v_matches[1];
  END IF;

  RETURN NULL;
END;
$function$;

COMMENT ON FUNCTION public.resolve_site_product_category_id(text, text) IS
  'Returns a category only for a unique exact product_url_keys match or unique canonical category-route suffix. Prefilters categories by indexed canonical domain, short-circuits per-category JSON key checks, and returns NULL for ambiguity.';

REVOKE ALL ON FUNCTION public.resolve_site_product_category_id(text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_site_product_category_id(text, text)
  TO service_role;
