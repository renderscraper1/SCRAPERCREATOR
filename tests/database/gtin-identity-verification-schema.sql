-- Minimal production-shaped fixture for the GTIN identity proof migration.
-- Executed only in the disposable PostgreSQL service used by GitHub Actions.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE OR REPLACE FUNCTION public.is_valid_global_gtin(p_code text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SET search_path TO pg_catalog
AS $function$
DECLARE
  v_len integer;
  v_sum integer := 0;
  v_i integer;
  v_weight integer;
BEGIN
  IF p_code IS NULL OR p_code !~ '^([0-9]{12}|[0-9]{13}|[0-9]{14})$' THEN
    RETURN false;
  END IF;
  v_len := char_length(p_code);
  FOR v_i IN 1..(v_len - 1) LOOP
    v_weight := CASE WHEN mod(v_len - v_i, 2) = 1 THEN 3 ELSE 1 END;
    v_sum := v_sum + substring(p_code FROM v_i FOR 1)::integer * v_weight;
  END LOOP;
  RETURN mod(10 - mod(v_sum, 10), 10) = right(p_code, 1)::integer;
END;
$function$;

CREATE OR REPLACE FUNCTION public.normalize_product_identity(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path TO pg_catalog
AS $function$
  SELECT btrim(regexp_replace(
    regexp_replace(lower(coalesce(p_value,'')), '[^a-z0-9]+', ' ', 'g'),
    '[[:space:]]+', ' ', 'g'
  ));
$function$;

CREATE TABLE public.global_products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  gtin text NOT NULL,
  gtin14_key text NOT NULL UNIQUE,
  name text,
  brand text,
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.product_identity_candidates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  candidate_key text NOT NULL UNIQUE,
  normalized_brand text NOT NULL,
  normalized_name text NOT NULL,
  sample_brand text,
  sample_name text,
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.product_extractions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  url text NOT NULL UNIQUE,
  domain text NOT NULL,
  ean text,
  ean_verified boolean NOT NULL DEFAULT false,
  name text,
  brand text,
  category text,
  global_product_id uuid REFERENCES public.global_products(id),
  identity_candidate_id uuid REFERENCES public.product_identity_candidates(id),
  identity_status text NOT NULL DEFAULT 'unmatched',
  identity_confidence numeric NOT NULL DEFAULT 0,
  fetched_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  price_observed_at timestamptz,
  price_observation_status text NOT NULL DEFAULT 'unknown'
);

CREATE OR REPLACE FUNCTION public.sync_product_global_identity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO public, pg_temp
AS $function$
DECLARE
  v_global_product_id uuid;
BEGIN
  IF coalesce(NEW.ean_verified,false) AND public.is_valid_global_gtin(NEW.ean) THEN
    INSERT INTO public.global_products(gtin,gtin14_key,name,brand)
    VALUES (NEW.ean,lpad(NEW.ean,14,'0'),nullif(NEW.name,''),nullif(NEW.brand,''))
    ON CONFLICT (gtin14_key) DO UPDATE SET last_seen_at=now(),updated_at=now()
    RETURNING id INTO v_global_product_id;
    NEW.global_product_id := v_global_product_id;
    NEW.identity_candidate_id := NULL;
    NEW.identity_status := 'gtin_confirmed';
    NEW.identity_confidence := 0.995;
  END IF;
  RETURN NEW;
END;
$function$;

CREATE TRIGGER product_extractions_global_identity_trigger
BEFORE INSERT OR UPDATE OF ean, ean_verified, name, brand
ON public.product_extractions
FOR EACH ROW EXECUTE FUNCTION public.sync_product_global_identity();

-- Legacy checksum-only row: before the new migration it is linked to a global product.
INSERT INTO public.product_extractions(
  url,domain,ean,ean_verified,name,brand
) VALUES (
  'https://legacy-shop.example/product/dove-400',
  'legacy-shop.example','7791293051017',true,
  'Dove Bond Intense Repair 400 Ml','Dove'
);

CREATE TABLE public.gtin_identity_fixture_baseline AS
SELECT url,global_product_id
FROM public.product_extractions
WHERE url='https://legacy-shop.example/product/dove-400';

CREATE OR REPLACE VIEW public.global_product_attribute_consensus
WITH (security_invoker = true)
AS
SELECT
  gp.id AS global_product_id,
  gp.gtin,
  min(pe.brand) AS consensus_brand,
  min(pe.category) AS consensus_category,
  0::numeric AS category_hint_evidence_confidence
FROM public.global_products gp
JOIN public.product_extractions pe ON pe.global_product_id=gp.id
WHERE pe.ean_verified = true AND public.is_valid_global_gtin(pe.ean)
GROUP BY gp.id,gp.gtin;

CREATE OR REPLACE VIEW public.product_extractions_enriched
WITH (security_invoker = true)
AS
SELECT
  pe.id,
  pe.url,
  pe.domain,
  pe.ean,
  pe.ean_verified,
  pe.name,
  pe.brand,
  pe.category,
  pe.global_product_id,
  pe.identity_candidate_id,
  pe.identity_status,
  pe.identity_confidence,
  pe.price_observed_at,
  pe.price_observation_status,
  coalesce(c.consensus_brand,pe.brand) AS effective_brand,
  coalesce(c.consensus_category,pe.category) AS effective_category,
  coalesce(c.category_hint_evidence_confidence,0::numeric) AS category_hint_evidence_confidence
FROM public.product_extractions pe
LEFT JOIN public.global_product_attribute_consensus c
  ON c.global_product_id=pe.global_product_id AND pe.ean_verified = true;

CREATE OR REPLACE VIEW public.global_product_offers
WITH (security_invoker = true)
AS
SELECT
  gp.id AS global_product_id,
  gp.gtin,
  pe.id AS product_extraction_id,
  pe.domain,
  pe.url,
  pe.ean AS source_ean,
  pe.effective_brand,
  pe.effective_category
FROM public.global_products gp
JOIN public.product_extractions_enriched pe ON pe.global_product_id = gp.id;

GRANT ALL ON public.global_products, public.product_identity_candidates, public.product_extractions TO service_role;
GRANT SELECT ON public.global_product_attribute_consensus, public.product_extractions_enriched, public.global_product_offers TO service_role;
GRANT EXECUTE ON FUNCTION public.is_valid_global_gtin(text), public.normalize_product_identity(text) TO service_role;
