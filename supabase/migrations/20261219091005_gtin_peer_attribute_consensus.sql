
CREATE INDEX IF NOT EXISTS product_extractions_gtin_attribute_evidence_idx
  ON public.product_extractions (global_product_id, domain)
  INCLUDE (brand, category)
  WHERE ean_verified = true AND global_product_id IS NOT NULL;

CREATE OR REPLACE VIEW public.global_product_attribute_consensus
WITH (security_invoker = true)
AS
 WITH source_rows AS (
         SELECT gp.id AS global_product_id,
            gp.gtin,
            gp.gtin14_key,
            pe.id AS product_extraction_id,
            lower(pe.domain) AS domain,
            pe.brand,
            NULLIF(normalize_product_identity(pe.brand), ''::text) AS normalized_brand,
            NULLIF(normalize_product_identity(pe.name), ''::text) AS normalized_name,
            COALESCE(((pe.evidence -> 'brand'::text) ->> 'confidence'::text)::numeric, 0::numeric) AS brand_evidence_confidence,
            pe.category,
            NULLIF(normalize_product_identity(pe.category), ''::text) AS normalized_category,
            COALESCE(((pe.evidence -> 'category'::text) ->> 'confidence'::text)::numeric, 0::numeric) AS category_evidence_confidence
           FROM global_products gp
             JOIN product_extractions pe ON pe.global_product_id = gp.id
          WHERE pe.ean_verified = true AND is_valid_global_gtin(pe.ean)
        ), identity_stats AS (
         SELECT source_rows.global_product_id,
            min(source_rows.gtin) AS gtin,
            min(source_rows.gtin14_key) AS gtin14_key,
            count(*)::integer AS source_record_count,
            count(DISTINCT source_rows.domain)::integer AS store_count,
            count(*) FILTER (WHERE source_rows.normalized_brand IS NULL)::integer AS records_missing_brand,
            count(*) FILTER (WHERE source_rows.normalized_category IS NULL)::integer AS records_missing_category,
            count(DISTINCT source_rows.normalized_brand) FILTER (WHERE source_rows.normalized_brand IS NOT NULL)::integer AS distinct_brand_count,
            count(DISTINCT source_rows.normalized_category) FILTER (WHERE source_rows.normalized_category IS NOT NULL)::integer AS distinct_category_count
           FROM source_rows
          GROUP BY source_rows.global_product_id
        ), brand_values AS (
         SELECT source_rows.global_product_id,
            source_rows.normalized_brand,
            min(source_rows.brand) AS candidate_brand,
            count(DISTINCT source_rows.domain)::integer AS supporting_store_count,
            count(DISTINCT source_rows.domain) FILTER (WHERE source_rows.normalized_name ~~ (('%'::text || source_rows.normalized_brand) || '%'::text) AND source_rows.brand_evidence_confidence >= 0.75)::integer AS name_corroborated_store_count,
            max(source_rows.brand_evidence_confidence) AS max_evidence_confidence,
            array_agg(DISTINCT source_rows.domain ORDER BY source_rows.domain) AS supporting_stores,
            count(*)::integer AS supporting_record_count
           FROM source_rows
          WHERE source_rows.normalized_brand IS NOT NULL
          GROUP BY source_rows.global_product_id, source_rows.normalized_brand
        ), brand_rollup AS (
         SELECT brand_values.global_product_id,
            count(*)::integer AS brand_candidate_count,
            jsonb_agg(jsonb_build_object('brand', brand_values.candidate_brand, 'normalized_brand', brand_values.normalized_brand, 'supporting_store_count', brand_values.supporting_store_count, 'name_corroborated_store_count', brand_values.name_corroborated_store_count, 'max_evidence_confidence', brand_values.max_evidence_confidence, 'supporting_record_count', brand_values.supporting_record_count, 'supporting_stores', brand_values.supporting_stores) ORDER BY brand_values.supporting_store_count DESC, brand_values.name_corroborated_store_count DESC, brand_values.normalized_brand) AS brand_candidates,
            (array_agg(brand_values.candidate_brand ORDER BY brand_values.supporting_store_count DESC, brand_values.normalized_brand))[1] AS top_brand,
            (array_agg(brand_values.supporting_store_count ORDER BY brand_values.supporting_store_count DESC, brand_values.normalized_brand))[1] AS top_brand_store_count,
            count(*) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75)::integer AS name_corroborated_candidate_count,
            min(brand_values.candidate_brand) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75) AS name_corroborated_brand,
            max(brand_values.supporting_store_count) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75) AS name_corroborated_supporting_store_count,
            max(brand_values.name_corroborated_store_count) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75) AS brand_name_match_store_count
           FROM brand_values
          GROUP BY brand_values.global_product_id
        ), category_values AS (
         SELECT source_rows.global_product_id,
            source_rows.normalized_category,
            min(source_rows.category) AS candidate_category,
            count(DISTINCT source_rows.domain)::integer AS supporting_store_count,
            max(source_rows.category_evidence_confidence) AS max_evidence_confidence,
            count(DISTINCT source_rows.domain) FILTER (WHERE source_rows.normalized_name ~~ (('%'::text || source_rows.normalized_category) || '%'::text) OR source_rows.normalized_category ~~ (('%'::text || source_rows.normalized_name) || '%'::text))::integer AS title_overlap_store_count,
            array_agg(DISTINCT source_rows.domain ORDER BY source_rows.domain) AS supporting_stores,
            count(*)::integer AS supporting_record_count
           FROM source_rows
          WHERE source_rows.normalized_category IS NOT NULL
          GROUP BY source_rows.global_product_id, source_rows.normalized_category
        ), category_rollup AS (
         SELECT category_values.global_product_id,
            jsonb_agg(jsonb_build_object('category', category_values.candidate_category, 'normalized_category', category_values.normalized_category, 'supporting_store_count', category_values.supporting_store_count, 'max_evidence_confidence', category_values.max_evidence_confidence, 'title_overlap_store_count', category_values.title_overlap_store_count, 'supporting_record_count', category_values.supporting_record_count, 'supporting_stores', category_values.supporting_stores) ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category) AS category_candidates,
            (array_agg(category_values.candidate_category ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category,
            (array_agg(category_values.supporting_store_count ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category_store_count,
            (array_agg(category_values.max_evidence_confidence ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category_confidence,
            (array_agg(category_values.title_overlap_store_count ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category_title_overlap_count
           FROM category_values
          GROUP BY category_values.global_product_id
        )
 SELECT s.global_product_id,
    s.gtin,
    s.gtin14_key,
    s.source_record_count,
    s.store_count,
    s.records_missing_brand,
    s.records_missing_category,
    s.distinct_brand_count,
    s.distinct_category_count,
    COALESCE(br.brand_candidates, '[]'::jsonb) AS brand_candidates,
        CASE
            WHEN s.store_count >= 2 AND s.distinct_brand_count = 1 AND COALESCE(br.top_brand_store_count, 0) >= 2 THEN br.top_brand
            WHEN s.store_count >= 2 AND COALESCE(br.name_corroborated_candidate_count, 0) = 1 THEN br.name_corroborated_brand
            ELSE NULL::text
        END AS consensus_brand,
        CASE
            WHEN s.distinct_brand_count = 0 THEN 'no_evidence'::text
            WHEN s.store_count = 1 THEN 'single_store_only'::text
            WHEN s.distinct_brand_count = 1 AND COALESCE(br.top_brand_store_count, 0) >= 2 THEN 'multi_store_consensus'::text
            WHEN COALESCE(br.name_corroborated_candidate_count, 0) = 1 THEN 'name_corroborated_resolution'::text
            WHEN s.distinct_brand_count > 1 THEN 'conflict'::text
            ELSE 'single_store_unverified'::text
        END AS brand_resolution_status,
        CASE
            WHEN s.store_count >= 2 AND s.distinct_brand_count = 1 AND COALESCE(br.top_brand_store_count, 0) >= 2 THEN COALESCE(br.top_brand_store_count, 0)
            WHEN s.store_count >= 2 AND COALESCE(br.name_corroborated_candidate_count, 0) = 1 THEN COALESCE(br.name_corroborated_supporting_store_count, 0)
            ELSE COALESCE(br.top_brand_store_count, 0)
        END AS brand_supporting_store_count,
    COALESCE(cr.category_candidates, '[]'::jsonb) AS category_candidates,
        CASE
            WHEN s.distinct_category_count = 1 AND COALESCE(cr.top_category_store_count, 0) >= 2 AND COALESCE(cr.top_category_title_overlap_count, 0) = 0 THEN cr.top_category
            ELSE NULL::text
        END AS consensus_category,
        CASE
            WHEN s.distinct_category_count = 0 THEN 'no_evidence'::text
            WHEN s.store_count = 1 THEN 'single_store_only'::text
            WHEN s.distinct_category_count > 1 THEN 'conflict'::text
            WHEN COALESCE(cr.top_category_store_count, 0) >= 2 AND COALESCE(cr.top_category_title_overlap_count, 0) = 0 THEN 'multi_store_consensus'::text
            WHEN COALESCE(cr.top_category_title_overlap_count, 0) > 0 THEN 'category_matches_product_title'::text
            WHEN COALESCE(cr.top_category_confidence, 0::numeric) >= 0.80 AND (normalize_product_identity(cr.top_category) <> ALL (ARRAY['productos'::text, 'tienda online'::text, 'one'::text, 'zorro'::text, 'marcas'::text, 'inicio'::text, 'home'::text])) THEN 'single_store_hint'::text
            ELSE 'low_confidence_or_generic'::text
        END AS category_resolution_status,
        CASE
            WHEN s.distinct_category_count = 1 AND s.store_count >= 2 AND COALESCE(cr.top_category_confidence, 0::numeric) >= 0.80 AND COALESCE(cr.top_category_title_overlap_count, 0) = 0 AND (normalize_product_identity(cr.top_category) <> ALL (ARRAY['productos'::text, 'tienda online'::text, 'one'::text, 'zorro'::text, 'marcas'::text, 'inicio'::text, 'home'::text])) THEN cr.top_category
            ELSE NULL::text
        END AS category_hint,
    COALESCE(cr.top_category_store_count, 0) AS category_supporting_store_count,
    COALESCE(br.brand_name_match_store_count, 0) AS brand_name_corroborated_store_count,
    COALESCE(br.name_corroborated_candidate_count, 0) AS brand_name_corroborated_candidate_count,
        CASE
            WHEN COALESCE(cr.top_category_title_overlap_count, 0) > 0 THEN 0::numeric
            ELSE COALESCE(cr.top_category_confidence, 0::numeric)
        END AS category_hint_evidence_confidence
   FROM identity_stats s
     LEFT JOIN brand_rollup br USING (global_product_id)
     LEFT JOIN category_rollup cr USING (global_product_id);;

CREATE OR REPLACE VIEW public.product_extractions_enriched
WITH (security_invoker = true)
AS
 SELECT pe.id,
    pe.url,
    pe.domain,
    pe.platform,
    pe.ean,
    pe.ean_verified,
    pe.name,
    pe.brand,
    pe.category,
    pe.subcategory,
    pe.image_url,
    pe.price,
    pe.currency,
    pe.status,
    pe.confidence,
    pe.evidence,
    pe.ai_used,
    pe.ai_model,
    pe.ai_input_tokens,
    pe.ai_output_tokens,
    pe.last_error,
    pe.fetched_at,
    pe.created_at,
    pe.updated_at,
    pe.global_product_id,
    pe.identity_candidate_id,
    pe.identity_status,
    pe.identity_confidence,
    pe.price_observed_at,
    pe.price_observation_status,
    COALESCE(c.consensus_brand, pe.brand) AS effective_brand,
        CASE
            WHEN c.consensus_brand IS NOT NULL AND NULLIF(btrim(pe.brand), ''::text) IS NULL THEN
            CASE
                WHEN c.brand_resolution_status = 'multi_store_consensus'::text THEN 'gtin_multi_store_inference'::text
                ELSE 'gtin_name_corroborated_inference'::text
            END
            WHEN c.consensus_brand IS NOT NULL AND normalize_product_identity(pe.brand) <> normalize_product_identity(c.consensus_brand) THEN 'gtin_name_corroborated_resolution'::text
            WHEN c.consensus_brand IS NOT NULL THEN 'source_observed_peer_confirmed'::text
            WHEN NULLIF(btrim(pe.brand), ''::text) IS NOT NULL THEN 'source_observed'::text
            ELSE 'unresolved'::text
        END AS effective_brand_source,
    COALESCE(c.brand_resolution_status, 'no_gtin_identity'::text) AS brand_resolution_status,
    COALESCE(c.brand_supporting_store_count, 0) AS brand_supporting_store_count,
    COALESCE(c.brand_candidates, '[]'::jsonb) AS brand_candidates,
    COALESCE(pe.category, c.consensus_category, c.category_hint) AS effective_category,
        CASE
            WHEN NULLIF(btrim(pe.category), ''::text) IS NOT NULL THEN 'source_observed'::text
            WHEN c.consensus_category IS NOT NULL THEN 'gtin_multi_store_consensus'::text
            WHEN c.category_hint IS NOT NULL THEN 'gtin_single_store_hint'::text
            ELSE 'unresolved'::text
        END AS effective_category_source,
    COALESCE(c.category_resolution_status, 'no_gtin_identity'::text) AS category_resolution_status,
        CASE
            WHEN NULLIF(btrim(pe.category), ''::text) IS NULL AND c.consensus_category IS NULL AND c.category_hint IS NOT NULL THEN c.category_hint
            ELSE NULL::text
        END AS category_hint,
    COALESCE(c.category_supporting_store_count, 0) AS category_supporting_store_count,
    COALESCE(c.category_candidates, '[]'::jsonb) AS category_candidates,
    COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence
   FROM product_extractions pe
     LEFT JOIN global_product_attribute_consensus c ON c.global_product_id = pe.global_product_id AND pe.ean_verified = true;;

CREATE OR REPLACE VIEW public.global_product_offers
WITH (security_invoker = true)
AS
 SELECT gp.id AS global_product_id,
    gp.gtin,
    pe.id AS product_extraction_id,
    pe.domain,
    pe.url,
    pe.name AS store_product_name,
    pe.brand AS store_brand,
    pe.price,
    upper(NULLIF(btrim(pe.currency), ''::text)) AS currency,
    pe.status AS extraction_status,
    pe.confidence,
    pe.fetched_at AS last_fetched_at,
    gp.gtin14_key,
    pe.ean AS source_ean,
    pe.price_observed_at,
    pe.price_observation_status,
    pe.effective_brand,
    pe.effective_brand_source,
    pe.effective_category,
    pe.effective_category_source,
    pe.brand_resolution_status,
    pe.category_resolution_status
   FROM global_products gp
     JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id;;

REVOKE ALL ON public.global_product_attribute_consensus FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.product_extractions_enriched FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.global_product_offers FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.global_product_attribute_consensus TO service_role;
GRANT SELECT ON public.product_extractions_enriched TO service_role;
GRANT SELECT ON public.global_product_offers TO service_role;
