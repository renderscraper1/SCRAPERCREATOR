CREATE SCHEMA IF NOT EXISTS private;

DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN;
  END IF;
END;
$roles$;

DROP VIEW IF EXISTS private.site_field_strategy_recommendations;
DROP TABLE IF EXISTS public.profile_guidance_recommendation_seed;
DROP TABLE IF EXISTS public.site_profiles;

CREATE TABLE public.site_profiles (
  domain text PRIMARY KEY,
  platform text,
  hints jsonb NOT NULL DEFAULT '{}'::jsonb,
  ean_locations jsonb NOT NULL DEFAULT '[]'::jsonb
);

CREATE TABLE public.profile_guidance_recommendation_seed (
  domain text NOT NULL,
  field text NOT NULL,
  preferred_method text NOT NULL,
  observations bigint NOT NULL,
  non_ai_observations bigint NOT NULL,
  ai_observations bigint NOT NULL,
  avg_confidence numeric,
  avg_non_ai_confidence numeric,
  verified_ean_observations bigint NOT NULL,
  complete_product_observations bigint NOT NULL,
  last_observed_at timestamptz,
  PRIMARY KEY (domain, field)
);

CREATE VIEW private.site_field_strategy_recommendations
WITH (security_invoker = true)
AS
SELECT
  domain,
  field,
  preferred_method,
  observations,
  non_ai_observations,
  ai_observations,
  avg_confidence,
  avg_non_ai_confidence,
  verified_ean_observations,
  complete_product_observations,
  last_observed_at
FROM public.profile_guidance_recommendation_seed;

INSERT INTO public.site_profiles(domain, platform, hints, ean_locations)
VALUES (
  'tiendalavirginia.com.ar',
  'Shopify',
  '{"last_fields_observed":{"brand":{"method":"json_ld_or_embedded_product","confidence":0.98}}}'::jsonb,
  '["json_ld_or_embedded_product","visible_labelled_sku_gtin"]'::jsonb
);

INSERT INTO public.profile_guidance_recommendation_seed(
  domain,field,preferred_method,observations,non_ai_observations,ai_observations,
  avg_confidence,avg_non_ai_confidence,verified_ean_observations,
  complete_product_observations,last_observed_at
)
VALUES
 ('tiendalavirginia.com.ar','brand','json_ld_or_embedded_product',40,38,2,0.98,0.98,0,18,now()),
 ('tiendalavirginia.com.ar','ean','visible_labelled_sku_gtin',35,35,0,0.90,0.90,35,18,now());
