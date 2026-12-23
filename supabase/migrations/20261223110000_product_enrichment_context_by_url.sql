SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

-- Keep the shared enriched view unchanged for broad/global consumers. This RPC
-- first seeks one extraction by its unique URL, then aggregates only peers for
-- that extraction's GTIN instead of rolling up every verified GTIN on reads.
CREATE OR REPLACE FUNCTION public.get_product_enrichment_context(p_url text)
RETURNS TABLE (
  ean text,
  name text,
  brand text,
  category text,
  subcategory text,
  platform text,
  evidence jsonb,
  ai_used boolean,
  ai_model text,
  ai_input_tokens integer,
  ai_output_tokens integer,
  effective_brand text,
  effective_brand_source text,
  effective_category text,
  effective_category_source text
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $function$
WITH product AS MATERIALIZED (
  SELECT
    pe.ean,
    pe.ean_verified,
    pe.name,
    pe.brand,
    pe.category,
    pe.subcategory,
    pe.platform,
    pe.evidence,
    pe.ai_used,
    pe.ai_model,
    pe.ai_input_tokens,
    pe.ai_output_tokens,
    pe.global_product_id
  FROM public.product_extractions pe
  WHERE pe.url = p_url
  LIMIT 1
),
source_rows AS MATERIALIZED (
  SELECT
    pe.global_product_id,
    lower(pe.domain) AS domain,
    pe.brand,
    NULLIF(public.normalize_product_identity(pe.brand), '') AS normalized_brand,
    NULLIF(public.normalize_product_identity(pe.name), '') AS normalized_name,
    COALESCE(((pe.evidence -> 'brand') ->> 'confidence')::numeric, 0::numeric)
      AS brand_evidence_confidence,
    pe.category,
    NULLIF(public.normalize_product_identity(pe.category), '') AS normalized_category,
    COALESCE(((pe.evidence -> 'category') ->> 'confidence')::numeric, 0::numeric)
      AS category_evidence_confidence
  FROM product selected
  JOIN public.global_products gp
    ON gp.id = selected.global_product_id
  JOIN public.product_extractions pe
    ON pe.global_product_id = gp.id
  WHERE selected.ean_verified = true
    AND pe.ean_verified = true
    AND public.is_valid_global_gtin(pe.ean)
),
identity_stats AS (
  SELECT
    source_rows.global_product_id,
    count(*)::integer AS source_record_count,
    count(DISTINCT source_rows.domain)::integer AS store_count,
    count(DISTINCT source_rows.normalized_brand)
      FILTER (WHERE source_rows.normalized_brand IS NOT NULL)::integer AS distinct_brand_count,
    count(DISTINCT source_rows.normalized_category)
      FILTER (WHERE source_rows.normalized_category IS NOT NULL)::integer AS distinct_category_count
  FROM source_rows
  GROUP BY source_rows.global_product_id
),
brand_values AS (
  SELECT
    source_rows.global_product_id,
    source_rows.normalized_brand,
    min(source_rows.brand) AS candidate_brand,
    count(DISTINCT source_rows.domain)::integer AS supporting_store_count,
    count(DISTINCT source_rows.domain) FILTER (
      WHERE source_rows.normalized_name
        ~~ (('%'::text || source_rows.normalized_brand) || '%'::text)
        AND source_rows.brand_evidence_confidence >= 0.75
    )::integer AS name_corroborated_store_count,
    max(source_rows.brand_evidence_confidence) AS max_evidence_confidence
  FROM source_rows
  WHERE source_rows.normalized_brand IS NOT NULL
  GROUP BY source_rows.global_product_id, source_rows.normalized_brand
),
brand_rollup AS (
  SELECT
    brand_values.global_product_id,
    (array_agg(
      brand_values.candidate_brand
      ORDER BY brand_values.supporting_store_count DESC,
               brand_values.normalized_brand
    ))[1] AS top_brand,
    (array_agg(
      brand_values.supporting_store_count
      ORDER BY brand_values.supporting_store_count DESC,
               brand_values.normalized_brand
    ))[1] AS top_brand_store_count,
    count(*) FILTER (
      WHERE brand_values.name_corroborated_store_count >= 1
        AND brand_values.max_evidence_confidence >= 0.75
    )::integer AS name_corroborated_candidate_count,
    min(brand_values.candidate_brand) FILTER (
      WHERE brand_values.name_corroborated_store_count >= 1
        AND brand_values.max_evidence_confidence >= 0.75
    ) AS name_corroborated_brand
  FROM brand_values
  GROUP BY brand_values.global_product_id
),
category_values AS (
  SELECT
    source_rows.global_product_id,
    source_rows.normalized_category,
    min(source_rows.category) AS candidate_category,
    count(DISTINCT source_rows.domain)::integer AS supporting_store_count,
    max(source_rows.category_evidence_confidence) AS max_evidence_confidence,
    count(DISTINCT source_rows.domain) FILTER (
      WHERE source_rows.normalized_name
        ~~ (('%'::text || source_rows.normalized_category) || '%'::text)
        OR source_rows.normalized_category
        ~~ (('%'::text || source_rows.normalized_name) || '%'::text)
    )::integer AS title_overlap_store_count
  FROM source_rows
  WHERE source_rows.normalized_category IS NOT NULL
  GROUP BY source_rows.global_product_id, source_rows.normalized_category
),
category_rollup AS (
  SELECT
    category_values.global_product_id,
    (array_agg(
      category_values.candidate_category
      ORDER BY category_values.supporting_store_count DESC,
               category_values.normalized_category
    ))[1] AS top_category,
    (array_agg(
      category_values.supporting_store_count
      ORDER BY category_values.supporting_store_count DESC,
               category_values.normalized_category
    ))[1] AS top_category_store_count,
    (array_agg(
      category_values.max_evidence_confidence
      ORDER BY category_values.supporting_store_count DESC,
               category_values.normalized_category
    ))[1] AS top_category_confidence,
    (array_agg(
      category_values.title_overlap_store_count
      ORDER BY category_values.supporting_store_count DESC,
               category_values.normalized_category
    ))[1] AS top_category_title_overlap_count
  FROM category_values
  GROUP BY category_values.global_product_id
),
identity_consensus AS (
  SELECT
    s.global_product_id,
    CASE
      WHEN s.store_count >= 2
        AND s.distinct_brand_count = 1
        AND COALESCE(br.top_brand_store_count, 0) >= 2
        THEN br.top_brand
      WHEN s.store_count >= 2
        AND COALESCE(br.name_corroborated_candidate_count, 0) = 1
        THEN br.name_corroborated_brand
      ELSE NULL::text
    END AS consensus_brand,
    CASE
      WHEN s.distinct_brand_count = 0 THEN 'no_evidence'::text
      WHEN s.store_count = 1 THEN 'single_store_only'::text
      WHEN s.distinct_brand_count = 1
        AND COALESCE(br.top_brand_store_count, 0) >= 2
        THEN 'multi_store_consensus'::text
      WHEN COALESCE(br.name_corroborated_candidate_count, 0) = 1
        THEN 'name_corroborated_resolution'::text
      WHEN s.distinct_brand_count > 1 THEN 'conflict'::text
      ELSE 'single_store_unverified'::text
    END AS brand_resolution_status,
    CASE
      WHEN s.distinct_category_count = 1
        AND COALESCE(cr.top_category_store_count, 0) >= 2
        AND COALESCE(cr.top_category_title_overlap_count, 0) = 0
        THEN cr.top_category
      ELSE NULL::text
    END AS consensus_category,
    CASE
      WHEN s.distinct_category_count = 1
        AND s.store_count >= 2
        AND COALESCE(cr.top_category_confidence, 0::numeric) >= 0.80
        AND COALESCE(cr.top_category_title_overlap_count, 0) = 0
        AND public.normalize_product_identity(cr.top_category) <> ALL (
          ARRAY['productos'::text, 'tienda online'::text, 'one'::text,
                'zorro'::text, 'marcas'::text, 'inicio'::text, 'home'::text]
        )
        THEN cr.top_category
      ELSE NULL::text
    END AS category_hint
  FROM identity_stats s
  LEFT JOIN brand_rollup br USING (global_product_id)
  LEFT JOIN category_rollup cr USING (global_product_id)
)
SELECT
  product.ean,
  product.name,
  product.brand,
  product.category,
  product.subcategory,
  product.platform,
  product.evidence,
  product.ai_used,
  product.ai_model,
  product.ai_input_tokens,
  product.ai_output_tokens,
  COALESCE(consensus.consensus_brand, product.brand) AS effective_brand,
  CASE
    WHEN consensus.consensus_brand IS NOT NULL
      AND NULLIF(btrim(product.brand), '') IS NULL
      THEN CASE
        WHEN consensus.brand_resolution_status = 'multi_store_consensus'
          THEN 'gtin_multi_store_inference'::text
        ELSE 'gtin_name_corroborated_inference'::text
      END
    WHEN consensus.consensus_brand IS NOT NULL
      AND public.normalize_product_identity(product.brand)
          <> public.normalize_product_identity(consensus.consensus_brand)
      THEN 'gtin_name_corroborated_resolution'::text
    WHEN consensus.consensus_brand IS NOT NULL
      THEN 'source_observed_peer_confirmed'::text
    WHEN NULLIF(btrim(product.brand), '') IS NOT NULL
      THEN 'source_observed'::text
    ELSE 'unresolved'::text
  END AS effective_brand_source,
  COALESCE(product.category, consensus.consensus_category, consensus.category_hint)
    AS effective_category,
  CASE
    WHEN NULLIF(btrim(product.category), '') IS NOT NULL
      THEN 'source_observed'::text
    WHEN consensus.consensus_category IS NOT NULL
      THEN 'gtin_multi_store_consensus'::text
    WHEN consensus.category_hint IS NOT NULL
      THEN 'gtin_single_store_hint'::text
    ELSE 'unresolved'::text
  END AS effective_category_source
FROM product
LEFT JOIN identity_consensus consensus
  ON consensus.global_product_id = product.global_product_id
 AND product.ean_verified = true;
$function$;

REVOKE ALL ON FUNCTION public.get_product_enrichment_context(text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_product_enrichment_context(text)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
