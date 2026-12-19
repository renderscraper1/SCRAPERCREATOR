-- Global product identity: confirmed GTINs and separate provisional name/brand candidates.
-- GTIN-8 is intentionally excluded from confirmed cross-store matching until the
-- extractor records an unambiguous source field for it; generic digit captures
-- have historically truncated longer barcodes to 8 digits.

CREATE OR REPLACE FUNCTION public.normalize_product_identity(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, public
AS $$
  SELECT btrim(
    regexp_replace(
      regexp_replace(
        lower(translate(coalesce(p_value, ''), 'áéíóúüñ', 'aeiouun')),
        '[^a-z0-9]+', ' ', 'g'
      ),
      '[[:space:]]+', ' ', 'g'
    )
  );
$$;

CREATE OR REPLACE FUNCTION public.is_valid_global_gtin(p_code text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog
AS $$
DECLARE
  v_len integer;
  v_sum integer := 0;
  v_i integer;
  v_weight integer;
BEGIN
  IF p_code IS NULL OR p_code !~ '^(12|13|14)$' THEN
    RETURN false;
  END IF;

  v_len := char_length(p_code);
  FOR v_i IN 1..(v_len - 1) LOOP
    v_weight := CASE WHEN mod(v_len - v_i, 2) = 1 THEN 3 ELSE 1 END;
    v_sum := v_sum + substring(p_code FROM v_i FOR 1)::integer * v_weight;
  END LOOP;

  RETURN mod(10 - mod(v_sum, 10), 10) = right(p_code, 1)::integer;
END;
$$;

CREATE TABLE IF NOT EXISTS public.global_products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  gtin text NOT NULL,
  name text,
  brand text,
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT global_products_gtin_format_check CHECK (gtin ~ '^(12|13|14)$'),
  CONSTRAINT global_products_gtin_unique UNIQUE (gtin)
);

CREATE TABLE IF NOT EXISTS public.product_identity_candidates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  candidate_key text NOT NULL,
  normalized_brand text NOT NULL,
  normalized_name text NOT NULL,
  sample_brand text,
  sample_name text,
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT product_identity_candidates_key_unique UNIQUE (candidate_key),
  CONSTRAINT product_identity_candidates_key_check CHECK (candidate_key ~ '^[0-9a-f]{32}$')
);

ALTER TABLE public.product_extractions
  ADD COLUMN IF NOT EXISTS global_product_id uuid REFERENCES public.global_products(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS identity_candidate_id uuid REFERENCES public.product_identity_candidates(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS identity_status text NOT NULL DEFAULT 'unmatched',
  ADD COLUMN IF NOT EXISTS identity_confidence numeric NOT NULL DEFAULT 0;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.product_extractions'::regclass
      AND conname = 'product_extractions_identity_status_check'
  ) THEN
    ALTER TABLE public.product_extractions
      ADD CONSTRAINT product_extractions_identity_status_check
      CHECK (identity_status IN ('unmatched','gtin_confirmed','brand_name_candidate','insufficient_data'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.product_extractions'::regclass
      AND conname = 'product_extractions_identity_confidence_check'
  ) THEN
    ALTER TABLE public.product_extractions
      ADD CONSTRAINT product_extractions_identity_confidence_check
      CHECK (identity_confidence >= 0 AND identity_confidence <= 1);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.product_extractions'::regclass
      AND conname = 'product_extractions_single_identity_link_check'
  ) THEN
    ALTER TABLE public.product_extractions
      ADD CONSTRAINT product_extractions_single_identity_link_check
      CHECK (NOT (global_product_id IS NOT NULL AND identity_candidate_id IS NOT NULL));
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS product_extractions_global_product_id_idx
  ON public.product_extractions(global_product_id)
  WHERE global_product_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS product_extractions_identity_candidate_id_idx
  ON public.product_extractions(identity_candidate_id)
  WHERE identity_candidate_id IS NOT NULL;

ALTER TABLE public.global_products ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_identity_candidates ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.global_products FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.product_identity_candidates FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.global_products TO service_role;
GRANT ALL ON TABLE public.product_identity_candidates TO service_role;

CREATE OR REPLACE FUNCTION public.sync_product_global_identity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_gtin text;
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
    INSERT INTO public.global_products(gtin, name, brand)
    VALUES (v_gtin, nullif(NEW.name, ''), nullif(NEW.brand, ''))
    ON CONFLICT (gtin) DO UPDATE
      SET name = coalesce(nullif(public.global_products.name, ''), EXCLUDED.name),
          brand = coalesce(nullif(public.global_products.brand, ''), EXCLUDED.brand),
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

  -- Exact normalized brand + full product name is only a provisional candidate.
  -- Numeric size/model tokens are preserved so different variants stay separate.
  IF length(v_brand_norm) >= 2 AND length(v_name_norm) >= 8 THEN
    v_candidate_key := md5(v_brand_norm || chr(31) || v_name_norm);

    INSERT INTO public.product_identity_candidates(
      candidate_key, normalized_brand, normalized_name, sample_brand, sample_name
    )
    VALUES (
      v_candidate_key, v_brand_norm, v_name_norm,
      nullif(NEW.brand, ''), nullif(NEW.name, '')
    )
    ON CONFLICT (candidate_key) DO UPDATE
      SET sample_brand = coalesce(nullif(public.product_identity_candidates.sample_brand, ''), EXCLUDED.sample_brand),
          sample_name = coalesce(nullif(public.product_identity_candidates.sample_name, ''), EXCLUDED.sample_name),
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

REVOKE ALL ON FUNCTION public.normalize_product_identity(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.is_valid_global_gtin(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_product_global_identity() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.normalize_product_identity(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.is_valid_global_gtin(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.sync_product_global_identity() TO service_role;

DROP TRIGGER IF EXISTS product_extractions_global_identity_trigger ON public.product_extractions;
CREATE TRIGGER product_extractions_global_identity_trigger
BEFORE INSERT OR UPDATE OF ean, ean_verified, name, brand
ON public.product_extractions
FOR EACH ROW
EXECUTE FUNCTION public.sync_product_global_identity();

-- Backfill the existing corpus through the same trigger used for all future writes.
UPDATE public.product_extractions
SET ean_verified = ean_verified;

COMMENT ON TABLE public.global_products IS
  'Confirmed cross-store product identities, keyed only by valid 12-14 digit GTIN.';
COMMENT ON TABLE public.product_identity_candidates IS
  'Provisional exact normalized brand+name groups; never treated as confirmed global products.';
COMMENT ON COLUMN public.product_extractions.global_product_id IS
  'Confirmed global product link derived from a verified 12-14 digit GTIN.';
COMMENT ON COLUMN public.product_extractions.identity_candidate_id IS
  'Provisional exact brand+name candidate; not a confirmed product merge.';
