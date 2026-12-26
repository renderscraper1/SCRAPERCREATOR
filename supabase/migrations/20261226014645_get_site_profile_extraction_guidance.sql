-- Expose one store's historical per-field method profile to the Edge extractor.
-- The recommendations describe observed prevalence/confidence, not independent accuracy.
-- This read-only RPC does not change extraction selection or precedence.

CREATE OR REPLACE FUNCTION public.get_site_profile_extraction_guidance(p_domain text)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  WITH normalized AS (
    SELECT CASE
      WHEN pg_catalog.left(pg_catalog.lower(pg_catalog.btrim(COALESCE(p_domain, ''))), 4) = 'www.'
        THEN pg_catalog.substr(pg_catalog.lower(pg_catalog.btrim(COALESCE(p_domain, ''))), 5)
      ELSE pg_catalog.lower(pg_catalog.btrim(COALESCE(p_domain, '')))
    END AS domain
  )
  SELECT CASE
    WHEN normalized.domain = '' THEN NULL
    ELSE pg_catalog.jsonb_build_object(
      'domain', normalized.domain,
      'platform', profile.platform,
      'hints', COALESCE(profile.hints, '{}'::jsonb),
      'ean_locations', COALESCE(profile.ean_locations, '[]'::jsonb),
      'field_recommendations', COALESCE((
        SELECT pg_catalog.jsonb_object_agg(
          recommendation.field,
          pg_catalog.jsonb_build_object(
            'preferred_method', recommendation.preferred_method,
            'observations', recommendation.observations,
            'non_ai_observations', recommendation.non_ai_observations,
            'ai_observations', recommendation.ai_observations,
            'avg_confidence', recommendation.avg_confidence,
            'avg_non_ai_confidence', recommendation.avg_non_ai_confidence,
            'verified_ean_observations', recommendation.verified_ean_observations,
            'complete_product_observations', recommendation.complete_product_observations,
            'last_observed_at', recommendation.last_observed_at
          )
        )
        FROM private.site_field_strategy_recommendations AS recommendation
        WHERE recommendation.domain = normalized.domain
      ), '{}'::jsonb),
      'guidance_kind', 'historical_method_prevalence_not_accuracy',
      'selection_changed', false
    )
  END
  FROM normalized
  LEFT JOIN public.site_profiles AS profile
    ON profile.domain = normalized.domain;
$function$;

REVOKE ALL ON FUNCTION public.get_site_profile_extraction_guidance(text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_site_profile_extraction_guidance(text)
  TO service_role;

COMMENT ON FUNCTION public.get_site_profile_extraction_guidance(text) IS
  'Returns one domain profile and read-only historical per-field method recommendations for the Edge extractor. The values are shadow guidance only, not independent accuracy proof or extraction precedence.';
