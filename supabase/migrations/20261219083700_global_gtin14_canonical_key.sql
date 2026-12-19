-- Store a canonical GTIN-14 key while preserving every source's original EAN/GTIN.
-- Left-padding to 14 digits makes GTIN-12/13 representations equivalent; a nonzero
-- GTIN-14 indicator digit is preserved and therefore remains a distinct trade item.

ALTER TABLE public.global_products
  ADD COLUMN IF NOT EXISTS gtin14_key text;

UPDATE public.global_products
SET gtin14_key = lpad(gtin,14,'0')
WHERE gtin14_key IS NULL;

ALTER TABLE public.global_products
  ALTER COLUMN gtin14_key SET NOT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.global_products'::regclass
      AND conname='global_products_gtin14_key_check'
  ) THEN
    ALTER TABLE public.global_products
      ADD CONSTRAINT global_products_gtin14_key_check
      CHECK (
        gtin14_key ~ '^[0-9]{14}$'
        AND public.is_valid_global_gtin(gtin14_key)
      );
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS global_products_gtin14_key_uidx
  ON public.global_products(gtin14_key);

CREATE OR REPLACE FUNCTION public.sync_product_global_identity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_gtin text;
  v_gtin14_key text;
  v_global_product_id uuid;
  v_candidate_id uuid;
  v_brand_norm text;
  v_name_norm text;
  v_candidate_key text;
BEGIN
  v_gtin := NULL;
  IF coalesce(NEW.ean_verified, false)
     AND public.is_valid_global_gtin(NEW.ean) THEN
    v_gtin := NEW.ean;
  END IF;

  IF v_gtin IS NOT NULL THEN
    v_gtin14_key := lpad(v_gtin,14,'0');

    INSERT INTO public.global_products(gtin,gtin14_key,name,brand)
    VALUES (v_gtin,v_gtin14_key,nullif(NEW.name,''),nullif(NEW.brand,''))
    ON CONFLICT (gtin14_key) DO UPDATE
      SET name = coalesce(nullif(public.global_products.name,''),EXCLUDED.name),
          brand = coalesce(nullif(public.global_products.brand,''),EXCLUDED.brand),
          last_seen_at = now(),
          updated_at = now()
    RETURNING id INTO v_global_product_id;

    NEW.global_product_id := v_global_product_id;
    NEW.identity_candidate_id := NULL;
    NEW.identity_status := 'gtin_confirmed';
    NEW.identity_confidence := 0.995;
    RETURN NEW;
  END IF;

  v_brand_norm := public.normalize_product_identity(NEW.brand);
  v_name_norm := public.normalize_product_identity(NEW.name);

  IF length(v_brand_norm) >= 2 AND length(v_name_norm) >= 8 THEN
    v_candidate_key := md5(v_brand_norm || chr(31) || v_name_norm);

    INSERT INTO public.product_identity_candidates(
      candidate_key,normalized_brand,normalized_name,sample_brand,sample_name
    )
    VALUES (
      v_candidate_key,v_brand_norm,v_name_norm,
      nullif(NEW.brand,''),nullif(NEW.name,'')
    )
    ON CONFLICT (candidate_key) DO UPDATE
      SET sample_brand = coalesce(nullif(public.product_identity_candidates.sample_brand,''),EXCLUDED.sample_brand),
          sample_name = coalesce(nullif(public.product_identity_candidates.sample_name,''),EXCLUDED.sample_name),
          last_seen_at = now(),
          updated_at = now()
    RETURNING id INTO v_candidate_id;

    NEW.global_product_id := NULL;
    NEW.identity_candidate_id := v_candidate_id;
    NEW.identity_status := 'brand_name_candidate';
    NEW.identity_confidence := 0.86;
    RETURN NEW;
  END IF;

  NEW.global_product_id := NULL;
  NEW.identity_candidate_id := NULL;
  NEW.identity_status := 'insufficient_data';
  NEW.identity_confidence := 0;
  RETURN NEW;
END;
$$;

-- Re-evaluate existing source records through the canonical-key-aware trigger.
UPDATE public.product_extractions
SET ean_verified = ean_verified;

CREATE OR REPLACE VIEW public.global_product_offers
WITH (security_invoker = true)
AS
SELECT
  gp.id AS global_product_id,
  gp.gtin,
  pe.id AS product_extraction_id,
  pe.domain,
  pe.url,
  pe.name AS store_product_name,
  pe.brand AS store_brand,
  pe.price,
  upper(nullif(btrim(pe.currency),'')) AS currency,
  pe.status AS extraction_status,
  pe.confidence,
  pe.fetched_at AS last_fetched_at,
  gp.gtin14_key,
  pe.ean AS source_ean
FROM public.global_products gp
JOIN public.product_extractions pe
  ON pe.global_product_id = gp.id;

COMMENT ON COLUMN public.global_products.gtin14_key IS
  'Canonical zero-padded GTIN-14 identity key; source EAN/GTIN representations remain on product_extractions.';
