DO $test$
DECLARE
  full_guidance jsonb;
  profile_only jsonb;
  missing_profile jsonb;
  routine regprocedure := 'public.get_site_profile_extraction_guidance(text,boolean)'::regprocedure;
BEGIN
  IF has_function_privilege('anon', routine, 'EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute get_site_profile_extraction_guidance';
  END IF;
  IF has_function_privilege('authenticated', routine, 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated must not execute get_site_profile_extraction_guidance';
  END IF;
  IF NOT has_function_privilege('service_role', routine, 'EXECUTE') THEN
    RAISE EXCEPTION 'service_role must execute get_site_profile_extraction_guidance';
  END IF;

  full_guidance := public.get_site_profile_extraction_guidance(
    'WWW.TiendaLaVirginia.com.ar',
    true
  );
  IF full_guidance->>'domain' <> 'tiendalavirginia.com.ar' THEN
    RAISE EXCEPTION 'domain normalization failed: %', full_guidance->>'domain';
  END IF;
  IF full_guidance->>'platform' <> 'Shopify' THEN
    RAISE EXCEPTION 'store platform did not round-trip';
  END IF;
  IF full_guidance->'field_recommendations'->'brand'->>'preferred_method'
     <> 'json_ld_or_embedded_product' THEN
    RAISE EXCEPTION 'brand recommendation did not round-trip';
  END IF;
  IF (full_guidance->'field_recommendations'->'ean'->>'verified_ean_observations')::bigint <> 35 THEN
    RAISE EXCEPTION 'EAN supporting observation count did not round-trip';
  END IF;
  IF full_guidance->>'guidance_sampled' <> 'true'
     OR full_guidance->>'selection_changed' <> 'false' THEN
    RAISE EXCEPTION 'guidance must be marked sampled and read-only';
  END IF;

  profile_only := public.get_site_profile_extraction_guidance(
    'tiendalavirginia.com.ar',
    false
  );
  IF profile_only->>'platform' <> 'Shopify' THEN
    RAISE EXCEPTION 'profile-only call lost platform';
  END IF;
  IF profile_only->'field_recommendations' <> '{}'::jsonb THEN
    RAISE EXCEPTION 'unsampled call must not return or calculate recommendations';
  END IF;
  IF profile_only->>'guidance_sampled' <> 'false' THEN
    RAISE EXCEPTION 'unsampled call was not marked false';
  END IF;

  missing_profile := public.get_site_profile_extraction_guidance(
    'unknown-store.example',
    true
  );
  IF missing_profile->>'domain' <> 'unknown-store.example'
     OR missing_profile->'field_recommendations' <> '{}'::jsonb THEN
    RAISE EXCEPTION 'unknown store must return an empty profile safely';
  END IF;
END;
$test$;

SET ROLE service_role;
SELECT public.get_site_profile_extraction_guidance('tiendalavirginia.com.ar', true);
RESET ROLE;

SELECT 'profile-guidance RPC security and behavior tests passed' AS result;
