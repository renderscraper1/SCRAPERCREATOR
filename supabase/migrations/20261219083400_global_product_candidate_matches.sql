-- Provisional exact-name matches across stores, kept separate from confirmed GTIN identities.
CREATE OR REPLACE VIEW public.product_identity_candidate_matches
WITH (security_invoker = true)
AS
SELECT
  c.id AS candidate_id,
  c.normalized_brand,
  c.normalized_name,
  c.sample_brand,
  c.sample_name,
  'exact_normalized_brand_and_full_name'::text AS match_basis,
  count(pe.id)::integer AS source_record_count,
  count(DISTINCT pe.domain)::integer AS store_count,
  array_agg(DISTINCT pe.domain ORDER BY pe.domain) AS stores,
  jsonb_agg(
    jsonb_build_object(
      'product_extraction_id',pe.id,
      'domain',pe.domain,
      'url',pe.url,
      'name',pe.name,
      'brand',pe.brand,
      'ean',pe.ean,
      'ean_verified',pe.ean_verified,
      'status',pe.status,
      'confidence',pe.confidence
    )
    ORDER BY pe.domain,pe.url
  ) AS source_records,
  c.first_seen_at,
  c.last_seen_at
FROM public.product_identity_candidates c
JOIN public.product_extractions pe
  ON pe.identity_candidate_id = c.id
GROUP BY c.id,c.normalized_brand,c.normalized_name,c.sample_brand,c.sample_name,c.first_seen_at,c.last_seen_at
HAVING count(DISTINCT pe.domain)>1;

REVOKE ALL ON TABLE public.product_identity_candidate_matches FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.product_identity_candidate_matches TO service_role;

COMMENT ON VIEW public.product_identity_candidate_matches IS
  'Exact normalized brand+full-name matches across multiple stores. Provisional only; never treated as confirmed GTIN identity.';
