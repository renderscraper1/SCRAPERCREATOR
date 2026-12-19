-- Read-only validation queries for unique product-to-category context resolution.
-- Run after migration 20261219105000_resolve_product_category_membership.sql.

-- Pending jobs with unique catalog membership by domain.
SELECT
  lower(regexp_replace(split_part(q.url, '/', 3), '^www\.', '')) AS domain,
  count(*) AS pending_jobs_missing_category_id,
  count(*) FILTER (
    WHERE public.resolve_site_product_category_id(
      lower(regexp_replace(split_part(q.url, '/', 3), '^www\\.', '')),
      q.url
    ) IS NOT NULL
  ) AS pending_jobs_with_unique_category_match
FROM public.product_extraction_queue q
WHERE q.status = 'pending'
  AND q.category_id IS NULL
GROUP BY 1
ORDER BY pending_jobs_with_unique_category_match DESC, domain;

-- Known Super Coco examples: unique category suffix mappings should resolve;
-- a product listed under multiple categories should remain NULL.
SELECT
  public.resolve_site_product_category_id(
    'supercoco.com.ar',
    'https://supercoco.com.ar/producto/aperitivo-cinzano-rosso-450ml'
  ) AS unique_match_id,
  public.resolve_site_product_category_id(
    'supercoco.com.ar',
    'https://supercoco.com.ar/producto/arandanos-congelados-green-life-300g'
  ) AS ambiguous_match_expected_null;
