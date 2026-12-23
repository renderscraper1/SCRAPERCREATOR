-- Separate checksum validity from product-to-GTIN identity verification.
-- Existing identity links are not rewritten or deleted in this migration; trusted
-- global views hide legacy checksum-only links until they are independently verified.
SET lock_timeout = '1500ms';
SET statement_timeout = '20s';

ALTER TABLE public.product_extractions
  ADD COLUMN IF NOT EXISTS ean_identity_verified boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS ean_identity_verified_at timestamptz,
  ADD COLUMN IF NOT EXISTS ean_identity_verification_source text,
  ADD COLUMN IF NOT EXISTS ean_identity_verification_evidence jsonb NOT NULL DEFAULT '{}'::jsonb;

COMMENT ON COLUMN public.product_extractions.ean_verified IS
  'GTIN checksum validity only. This flag does not prove that the GTIN belongs to the extracted product.';
COMMENT ON COLUMN public.product_extractions.ean_identity_verified IS
  'Independent product-to-GTIN identity verification. Only this flag permits linking a row into global_products.';
COMMENT ON COLUMN public.product_extractions.ean_identity_verification_source IS
  'Accepted proof source: independent_reference_match or human_review.';
COMMENT ON COLUMN public.product_extractions.ean_identity_verification_evidence IS
  'Auditable proof metadata for product-to-GTIN identity; raw HTML must not be stored here.';

DO $constraint$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.product_extractions'::regclass
      AND conname = 'product_extractions_ean_identity_verification_check'
  ) THEN
    ALTER TABLE public.product_extractions
      ADD CONSTRAINT product_extractions_ean_identity_verification_check
      CHECK (
        (
          ean_identity_verified = false
          AND ean_identity_verified_at IS NULL
          AND ean_identity_verification_source IS NULL
          AND ean_identity_verification_evidence = '{}'::jsonb
        )
        OR
        (
          ean_identity_verified = true
          AND ean_verified = true
          AND public.is_valid_global_gtin(ean)
          AND ean !~ '^0+
          AND ean_identity_verification_source IS NOT NULL
          AND ean_identity_verification_source IS NOT NULL
          AND ean_identity_verification_source IN ('independent_reference_match','human_review')
          AND jsonb_typeof(ean_identity_verification_evidence) = 'object'
          AND ean_identity_verification_evidence <> '{}'::jsonb
        )
      );
  END IF;
END
$constraint$;

CREATE OR REPLACE FUNCTION public.sync_product_global_identity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_gtin text;
  v_gtin14_key text;
  v_global_product_id uuid;
  v_candidate_id uuid;
  v_brand_norm text;
  v_name_norm text;
  v_candidate_key text;
  v_reference_gtin text;
BEGIN
  -- A changed GTIN invalidates an earlier product-to-GTIN decision. It must be
  -- independently re-verified in a separate operation against the new value.
  IF TG_OP = 'UPDATE' AND NEW.ean IS DISTINCT FROM OLD.ean THEN
    NEW.ean_identity_verified := false;
    NEW.ean_identity_verified_at := NULL;
    NEW.ean_identity_verification_source := NULL;
    NEW.ean_identity_verification_evidence := '{}'::jsonb;
  END IF;

  -- Preserve the legacy field's narrow meaning: checksum-valid, not identity-valid.
  NEW.ean_verified := COALESCE(public.is_valid_global_gtin(NEW.ean), false);

  IF NEW.ean_identity_verified THEN
    IF NOT NEW.ean_verified
       OR NEW.ean_identity_verified_at IS NULL
       OR NEW.ean_identity_verification_source IS NULL
       OR NEW.ean_identity_verification_source NOT IN ('independent_reference_match','human_review')
       OR jsonb_typeof(NEW.ean_identity_verification_evidence) <> 'object'
       OR NEW.ean_identity_verification_evidence = '{}'::jsonb THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'product-to-GTIN identity verification requires checksum-valid GTIN and auditable proof metadata';
    END IF;

    IF NEW.ean_identity_verification_source = 'independent_reference_match' THEN
      v_reference_gtin := NULLIF(btrim(NEW.ean_identity_verification_evidence->>'reference_gtin'), '');
      IF NULLIF(btrim(NEW.ean_identity_verification_evidence->>'reference_url'), '') IS NULL
         OR NEW.ean_identity_verification_evidence->>'reference_url' !~* '^https?://'
         OR NOT public.is_valid_global_gtin(v_reference_gtin)
         OR v_reference_gtin ~ '^0+
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'independent reference proof must include an HTTP(S) reference URL, matching canonical GTIN, and an exact normalized product-name match';
      END IF;
    ELSIF NEW.ean_identity_verification_source = 'human_review' THEN
      IF NULLIF(btrim(NEW.ean_identity_verification_evidence->>'review_id'), '') IS NULL
         OR NULLIF(btrim(NEW.ean_identity_verification_evidence->>'review_reason'), '') IS NULL THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'human review proof must include review_id and review_reason';
      END IF;
    END IF;

    v_gtin := NEW.ean;
  ELSE
    v_gtin := NULL;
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
$function$;

DROP TRIGGER IF EXISTS product_extractions_global_identity_trigger
  ON public.product_extractions;

CREATE TRIGGER product_extractions_global_identity_trigger
BEFORE INSERT OR UPDATE OF
  ean, ean_verified, ean_identity_verified, name, brand
ON public.product_extractions
FOR EACH ROW
EXECUTE FUNCTION public.sync_product_global_identity();

CREATE OR REPLACE FUNCTION public.verify_product_gtin_identity(
  p_url text,
  p_verification_source text,
  p_evidence jsonb
)
RETURNS TABLE (
  url text,
  ean text,
  global_product_id uuid,
  identity_status text
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_row public.product_extractions%ROWTYPE;
BEGIN
  IF NULLIF(btrim(p_url), '') IS NULL THEN
    RAISE EXCEPTION 'product URL is required';
  END IF;
  IF p_verification_source NOT IN ('independent_reference_match','human_review') THEN
    RAISE EXCEPTION 'unsupported product-to-GTIN verification source';
  END IF;
  IF p_evidence IS NULL OR jsonb_typeof(p_evidence) <> 'object' OR p_evidence = '{}'::jsonb THEN
    RAISE EXCEPTION 'auditable proof evidence is required';
  END IF;

  SELECT pe.* INTO v_row
  FROM public.product_extractions pe
  WHERE pe.url = p_url
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction not found for URL';
  END IF;
  IF NOT public.is_valid_global_gtin(v_row.ean) THEN
    RAISE EXCEPTION 'product has no checksum-valid GTIN to verify';
  END IF;

  UPDATE public.product_extractions pe
  SET ean_identity_verified = true,
      ean_identity_verified_at = clock_timestamp(),
      ean_identity_verification_source = p_verification_source,
      ean_identity_verification_evidence = p_evidence,
      updated_at = clock_timestamp()
  WHERE pe.id = v_row.id
  RETURNING pe.* INTO v_row;

  RETURN QUERY SELECT v_row.url, v_row.ean, v_row.global_product_id, v_row.identity_status;
END;
$function$;

REVOKE ALL ON FUNCTION public.verify_product_gtin_identity(text,text,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_product_gtin_identity(text,text,jsonb)
  TO service_role;

-- Rebuild dependent views so checksum-valid but identity-unverified legacy rows
-- cannot contribute to cross-store attributes or appear as trusted product offers.
DO $views$
DECLARE
  v_definition text;
BEGIN
  SELECT pg_get_viewdef('public.global_product_attribute_consensus'::regclass, true)
  INTO v_definition;
  IF position('pe.ean_verified = true AND is_valid_global_gtin(pe.ean)' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_attribute_consensus definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'pe.ean_verified = true AND is_valid_global_gtin(pe.ean)',
    'pe.ean_identity_verified = true AND pe.ean_verified = true AND is_valid_global_gtin(pe.ean)'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_attribute_consensus WITH (security_invoker = true) AS ' || v_definition;

  SELECT pg_get_viewdef('public.product_extractions_enriched'::regclass, true)
  INTO v_definition;
  IF position('pe.global_product_id,' IN v_definition) = 0
     OR position('pe.identity_status,' IN v_definition) = 0
     OR position('pe.price_observation_status,' IN v_definition) = 0
     OR position('pe.ean_verified = true' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'product_extractions_enriched definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'pe.global_product_id,',
    'CASE WHEN pe.ean_identity_verified THEN pe.global_product_id ELSE NULL::uuid END AS global_product_id,'
  );
  v_definition := replace(
    v_definition,
    'pe.identity_status,',
    'CASE
       WHEN pe.ean_identity_verified THEN pe.identity_status
       WHEN pe.global_product_id IS NOT NULL THEN ''legacy_gtin_checksum_only''
       WHEN pe.ean_verified THEN ''gtin_checksum_only''
       ELSE pe.identity_status
     END AS identity_status,'
  );
  v_definition := replace(
    v_definition,
    'pe.identity_confidence,',
    'CASE WHEN pe.ean_identity_verified THEN pe.identity_confidence ELSE 0::numeric END AS identity_confidence,'
  );
  v_definition := replace(
    v_definition,
    'COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence',
    'COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence,
    pe.ean_identity_verified,
    pe.ean_identity_verified_at,
    pe.ean_identity_verification_source,
    pe.ean_identity_verification_evidence'
  );
  v_definition := replace(
    v_definition,
    'pe.ean_verified = true',
    'pe.ean_identity_verified = true AND pe.ean_verified = true'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.product_extractions_enriched WITH (security_invoker = true) AS ' || v_definition;

  SELECT pg_get_viewdef('public.global_product_offers'::regclass, true)
  INTO v_definition;
  IF position('JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_offers definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id',
    'JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id AND pe.ean_identity_verified = true'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_offers WITH (security_invoker = true) AS ' || v_definition;
END;
$views$;

CREATE OR REPLACE VIEW public.product_extraction_gtin_identity_review
WITH (security_invoker = true)
AS
SELECT
  pe.id AS product_extraction_id,
  pe.url,
  pe.domain,
  pe.name,
  pe.brand,
  pe.ean,
  pe.ean_verified AS checksum_valid,
  pe.ean_identity_verified AS product_identity_verified,
  pe.ean_identity_verified_at,
  pe.ean_identity_verification_source,
  pe.ean_identity_verification_evidence,
  pe.global_product_id AS legacy_or_confirmed_global_product_id,
  pe.identity_status,
  CASE
    WHEN pe.global_product_id IS NOT NULL AND NOT pe.ean_identity_verified THEN 'legacy_checksum_only_global_link'
    WHEN pe.ean_verified AND NOT pe.ean_identity_verified THEN 'checksum_valid_identity_unconfirmed'
    WHEN NOT pe.ean_verified THEN 'invalid_or_missing_gtin_checksum'
    ELSE 'verified'
  END AS review_status,
  pe.fetched_at,
  pe.updated_at
FROM public.product_extractions pe
WHERE pe.ean IS NOT NULL
  AND (
    NOT pe.ean_verified
    OR NOT pe.ean_identity_verified
    OR (pe.global_product_id IS NOT NULL AND NOT pe.ean_identity_verified)
  );

REVOKE ALL ON TABLE public.product_extraction_gtin_identity_review
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.product_extraction_gtin_identity_review TO service_role;

RESET lock_timeout;
RESET statement_timeout;

          AND ean_identity_verified_at IS NOT NULL
          AND ean_identity_verification_source IS NOT NULL
          AND ean_identity_verification_source IN ('independent_reference_match','human_review')
          AND jsonb_typeof(ean_identity_verification_evidence) = 'object'
          AND ean_identity_verification_evidence <> '{}'::jsonb
        )
      );
  END IF;
END
$constraint$;

CREATE OR REPLACE FUNCTION public.sync_product_global_identity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_gtin text;
  v_gtin14_key text;
  v_global_product_id uuid;
  v_candidate_id uuid;
  v_brand_norm text;
  v_name_norm text;
  v_candidate_key text;
  v_reference_gtin text;
BEGIN
  -- A changed GTIN invalidates an earlier product-to-GTIN decision. It must be
  -- independently re-verified in a separate operation against the new value.
  IF TG_OP = 'UPDATE' AND NEW.ean IS DISTINCT FROM OLD.ean THEN
    NEW.ean_identity_verified := false;
    NEW.ean_identity_verified_at := NULL;
    NEW.ean_identity_verification_source := NULL;
    NEW.ean_identity_verification_evidence := '{}'::jsonb;
  END IF;

  -- Preserve the legacy field's narrow meaning: checksum-valid, not identity-valid.
  NEW.ean_verified := COALESCE(public.is_valid_global_gtin(NEW.ean), false);

  IF NEW.ean_identity_verified THEN
    IF NOT NEW.ean_verified
       OR NEW.ean_identity_verified_at IS NULL
       OR NEW.ean_identity_verification_source IS NULL
       OR NEW.ean_identity_verification_source NOT IN ('independent_reference_match','human_review')
       OR jsonb_typeof(NEW.ean_identity_verification_evidence) <> 'object'
       OR NEW.ean_identity_verification_evidence = '{}'::jsonb THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'product-to-GTIN identity verification requires checksum-valid GTIN and auditable proof metadata';
    END IF;

    IF NEW.ean_identity_verification_source = 'independent_reference_match' THEN
      v_reference_gtin := NULLIF(btrim(NEW.ean_identity_verification_evidence->>'reference_gtin'), '');
      IF NULLIF(btrim(NEW.ean_identity_verification_evidence->>'reference_url'), '') IS NULL
         OR NEW.ean_identity_verification_evidence->>'reference_url' !~* '^https?://'
         OR NOT public.is_valid_global_gtin(v_reference_gtin)
         OR lpad(v_reference_gtin,14,'0') <> lpad(NEW.ean,14,'0') THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'independent reference proof must include an HTTP(S) reference URL and the same canonical GTIN';
      END IF;
    ELSIF NEW.ean_identity_verification_source = 'human_review' THEN
      IF NULLIF(btrim(NEW.ean_identity_verification_evidence->>'review_id'), '') IS NULL
         OR NULLIF(btrim(NEW.ean_identity_verification_evidence->>'review_reason'), '') IS NULL THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'human review proof must include review_id and review_reason';
      END IF;
    END IF;

    v_gtin := NEW.ean;
  ELSE
    v_gtin := NULL;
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
$function$;

DROP TRIGGER IF EXISTS product_extractions_global_identity_trigger
  ON public.product_extractions;

CREATE TRIGGER product_extractions_global_identity_trigger
BEFORE INSERT OR UPDATE OF
  ean, ean_verified, ean_identity_verified, name, brand
ON public.product_extractions
FOR EACH ROW
EXECUTE FUNCTION public.sync_product_global_identity();

CREATE OR REPLACE FUNCTION public.verify_product_gtin_identity(
  p_url text,
  p_verification_source text,
  p_evidence jsonb
)
RETURNS TABLE (
  url text,
  ean text,
  global_product_id uuid,
  identity_status text
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_row public.product_extractions%ROWTYPE;
BEGIN
  IF NULLIF(btrim(p_url), '') IS NULL THEN
    RAISE EXCEPTION 'product URL is required';
  END IF;
  IF p_verification_source NOT IN ('independent_reference_match','human_review') THEN
    RAISE EXCEPTION 'unsupported product-to-GTIN verification source';
  END IF;
  IF p_evidence IS NULL OR jsonb_typeof(p_evidence) <> 'object' OR p_evidence = '{}'::jsonb THEN
    RAISE EXCEPTION 'auditable proof evidence is required';
  END IF;

  SELECT pe.* INTO v_row
  FROM public.product_extractions pe
  WHERE pe.url = p_url
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction not found for URL';
  END IF;
  IF NOT public.is_valid_global_gtin(v_row.ean) THEN
    RAISE EXCEPTION 'product has no checksum-valid GTIN to verify';
  END IF;

  UPDATE public.product_extractions pe
  SET ean_identity_verified = true,
      ean_identity_verified_at = clock_timestamp(),
      ean_identity_verification_source = p_verification_source,
      ean_identity_verification_evidence = p_evidence,
      updated_at = clock_timestamp()
  WHERE pe.id = v_row.id
  RETURNING pe.* INTO v_row;

  RETURN QUERY SELECT v_row.url, v_row.ean, v_row.global_product_id, v_row.identity_status;
END;
$function$;

REVOKE ALL ON FUNCTION public.verify_product_gtin_identity(text,text,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_product_gtin_identity(text,text,jsonb)
  TO service_role;

-- Rebuild dependent views so checksum-valid but identity-unverified legacy rows
-- cannot contribute to cross-store attributes or appear as trusted product offers.
DO $views$
DECLARE
  v_definition text;
BEGIN
  SELECT pg_get_viewdef('public.global_product_attribute_consensus'::regclass, true)
  INTO v_definition;
  IF position('pe.ean_verified = true AND is_valid_global_gtin(pe.ean)' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_attribute_consensus definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'pe.ean_verified = true AND is_valid_global_gtin(pe.ean)',
    'pe.ean_identity_verified = true AND pe.ean_verified = true AND is_valid_global_gtin(pe.ean)'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_attribute_consensus WITH (security_invoker = true) AS ' || v_definition;

  SELECT pg_get_viewdef('public.product_extractions_enriched'::regclass, true)
  INTO v_definition;
  IF position('pe.global_product_id,' IN v_definition) = 0
     OR position('pe.identity_status,' IN v_definition) = 0
     OR position('pe.price_observation_status,' IN v_definition) = 0
     OR position('pe.ean_verified = true' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'product_extractions_enriched definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'pe.global_product_id,',
    'CASE WHEN pe.ean_identity_verified THEN pe.global_product_id ELSE NULL::uuid END AS global_product_id,'
  );
  v_definition := replace(
    v_definition,
    'pe.identity_status,',
    'CASE
       WHEN pe.ean_identity_verified THEN pe.identity_status
       WHEN pe.global_product_id IS NOT NULL THEN ''legacy_gtin_checksum_only''
       WHEN pe.ean_verified THEN ''gtin_checksum_only''
       ELSE pe.identity_status
     END AS identity_status,'
  );
  v_definition := replace(
    v_definition,
    'pe.identity_confidence,',
    'CASE WHEN pe.ean_identity_verified THEN pe.identity_confidence ELSE 0::numeric END AS identity_confidence,'
  );
  v_definition := replace(
    v_definition,
    'COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence',
    'COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence,
    pe.ean_identity_verified,
    pe.ean_identity_verified_at,
    pe.ean_identity_verification_source,
    pe.ean_identity_verification_evidence'
  );
  v_definition := replace(
    v_definition,
    'pe.ean_verified = true',
    'pe.ean_identity_verified = true AND pe.ean_verified = true'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.product_extractions_enriched WITH (security_invoker = true) AS ' || v_definition;

  SELECT pg_get_viewdef('public.global_product_offers'::regclass, true)
  INTO v_definition;
  IF position('JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_offers definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id',
    'JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id AND pe.ean_identity_verified = true'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_offers WITH (security_invoker = true) AS ' || v_definition;
END;
$views$;

CREATE OR REPLACE VIEW public.product_extraction_gtin_identity_review
WITH (security_invoker = true)
AS
SELECT
  pe.id AS product_extraction_id,
  pe.url,
  pe.domain,
  pe.name,
  pe.brand,
  pe.ean,
  pe.ean_verified AS checksum_valid,
  pe.ean_identity_verified AS product_identity_verified,
  pe.ean_identity_verified_at,
  pe.ean_identity_verification_source,
  pe.ean_identity_verification_evidence,
  pe.global_product_id AS legacy_or_confirmed_global_product_id,
  pe.identity_status,
  CASE
    WHEN pe.global_product_id IS NOT NULL AND NOT pe.ean_identity_verified THEN 'legacy_checksum_only_global_link'
    WHEN pe.ean_verified AND NOT pe.ean_identity_verified THEN 'checksum_valid_identity_unconfirmed'
    WHEN NOT pe.ean_verified THEN 'invalid_or_missing_gtin_checksum'
    ELSE 'verified'
  END AS review_status,
  pe.fetched_at,
  pe.updated_at
FROM public.product_extractions pe
WHERE pe.ean IS NOT NULL
  AND (
    NOT pe.ean_verified
    OR NOT pe.ean_identity_verified
    OR (pe.global_product_id IS NOT NULL AND NOT pe.ean_identity_verified)
  );

REVOKE ALL ON TABLE public.product_extraction_gtin_identity_review
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.product_extraction_gtin_identity_review TO service_role;

RESET lock_timeout;
RESET statement_timeout;

         OR lpad(v_reference_gtin,14,'0') <> lpad(NEW.ean,14,'0')
         OR NULLIF(btrim(NEW.name), '') IS NULL
         OR NULLIF(btrim(NEW.ean_identity_verification_evidence->>'reference_name'), '') IS NULL
         OR public.normalize_product_identity(NEW.ean_identity_verification_evidence->>'reference_name')
              <> public.normalize_product_identity(NEW.name) THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'independent reference proof must include an HTTP(S) reference URL and the same canonical GTIN';
      END IF;
    ELSIF NEW.ean_identity_verification_source = 'human_review' THEN
      IF NULLIF(btrim(NEW.ean_identity_verification_evidence->>'review_id'), '') IS NULL
         OR NULLIF(btrim(NEW.ean_identity_verification_evidence->>'review_reason'), '') IS NULL THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'human review proof must include review_id and review_reason';
      END IF;
    END IF;

    v_gtin := NEW.ean;
  ELSE
    v_gtin := NULL;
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
$function$;

DROP TRIGGER IF EXISTS product_extractions_global_identity_trigger
  ON public.product_extractions;

CREATE TRIGGER product_extractions_global_identity_trigger
BEFORE INSERT OR UPDATE OF
  ean, ean_verified, ean_identity_verified, name, brand
ON public.product_extractions
FOR EACH ROW
EXECUTE FUNCTION public.sync_product_global_identity();

CREATE OR REPLACE FUNCTION public.verify_product_gtin_identity(
  p_url text,
  p_verification_source text,
  p_evidence jsonb
)
RETURNS TABLE (
  url text,
  ean text,
  global_product_id uuid,
  identity_status text
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_row public.product_extractions%ROWTYPE;
BEGIN
  IF NULLIF(btrim(p_url), '') IS NULL THEN
    RAISE EXCEPTION 'product URL is required';
  END IF;
  IF p_verification_source NOT IN ('independent_reference_match','human_review') THEN
    RAISE EXCEPTION 'unsupported product-to-GTIN verification source';
  END IF;
  IF p_evidence IS NULL OR jsonb_typeof(p_evidence) <> 'object' OR p_evidence = '{}'::jsonb THEN
    RAISE EXCEPTION 'auditable proof evidence is required';
  END IF;

  SELECT pe.* INTO v_row
  FROM public.product_extractions pe
  WHERE pe.url = p_url
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction not found for URL';
  END IF;
  IF NOT public.is_valid_global_gtin(v_row.ean) THEN
    RAISE EXCEPTION 'product has no checksum-valid GTIN to verify';
  END IF;

  UPDATE public.product_extractions pe
  SET ean_identity_verified = true,
      ean_identity_verified_at = clock_timestamp(),
      ean_identity_verification_source = p_verification_source,
      ean_identity_verification_evidence = p_evidence,
      updated_at = clock_timestamp()
  WHERE pe.id = v_row.id
  RETURNING pe.* INTO v_row;

  RETURN QUERY SELECT v_row.url, v_row.ean, v_row.global_product_id, v_row.identity_status;
END;
$function$;

REVOKE ALL ON FUNCTION public.verify_product_gtin_identity(text,text,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_product_gtin_identity(text,text,jsonb)
  TO service_role;

-- Rebuild dependent views so checksum-valid but identity-unverified legacy rows
-- cannot contribute to cross-store attributes or appear as trusted product offers.
DO $views$
DECLARE
  v_definition text;
BEGIN
  SELECT pg_get_viewdef('public.global_product_attribute_consensus'::regclass, true)
  INTO v_definition;
  IF position('pe.ean_verified = true AND is_valid_global_gtin(pe.ean)' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_attribute_consensus definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'pe.ean_verified = true AND is_valid_global_gtin(pe.ean)',
    'pe.ean_identity_verified = true AND pe.ean_verified = true AND is_valid_global_gtin(pe.ean)'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_attribute_consensus WITH (security_invoker = true) AS ' || v_definition;

  SELECT pg_get_viewdef('public.product_extractions_enriched'::regclass, true)
  INTO v_definition;
  IF position('pe.global_product_id,' IN v_definition) = 0
     OR position('pe.identity_status,' IN v_definition) = 0
     OR position('pe.price_observation_status,' IN v_definition) = 0
     OR position('pe.ean_verified = true' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'product_extractions_enriched definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'pe.global_product_id,',
    'CASE WHEN pe.ean_identity_verified THEN pe.global_product_id ELSE NULL::uuid END AS global_product_id,'
  );
  v_definition := replace(
    v_definition,
    'pe.identity_status,',
    'CASE
       WHEN pe.ean_identity_verified THEN pe.identity_status
       WHEN pe.global_product_id IS NOT NULL THEN ''legacy_gtin_checksum_only''
       WHEN pe.ean_verified THEN ''gtin_checksum_only''
       ELSE pe.identity_status
     END AS identity_status,'
  );
  v_definition := replace(
    v_definition,
    'pe.identity_confidence,',
    'CASE WHEN pe.ean_identity_verified THEN pe.identity_confidence ELSE 0::numeric END AS identity_confidence,'
  );
  v_definition := replace(
    v_definition,
    'COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence',
    'COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence,
    pe.ean_identity_verified,
    pe.ean_identity_verified_at,
    pe.ean_identity_verification_source,
    pe.ean_identity_verification_evidence'
  );
  v_definition := replace(
    v_definition,
    'pe.ean_verified = true',
    'pe.ean_identity_verified = true AND pe.ean_verified = true'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.product_extractions_enriched WITH (security_invoker = true) AS ' || v_definition;

  SELECT pg_get_viewdef('public.global_product_offers'::regclass, true)
  INTO v_definition;
  IF position('JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_offers definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id',
    'JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id AND pe.ean_identity_verified = true'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_offers WITH (security_invoker = true) AS ' || v_definition;
END;
$views$;

CREATE OR REPLACE VIEW public.product_extraction_gtin_identity_review
WITH (security_invoker = true)
AS
SELECT
  pe.id AS product_extraction_id,
  pe.url,
  pe.domain,
  pe.name,
  pe.brand,
  pe.ean,
  pe.ean_verified AS checksum_valid,
  pe.ean_identity_verified AS product_identity_verified,
  pe.ean_identity_verified_at,
  pe.ean_identity_verification_source,
  pe.ean_identity_verification_evidence,
  pe.global_product_id AS legacy_or_confirmed_global_product_id,
  pe.identity_status,
  CASE
    WHEN pe.global_product_id IS NOT NULL AND NOT pe.ean_identity_verified THEN 'legacy_checksum_only_global_link'
    WHEN pe.ean_verified AND NOT pe.ean_identity_verified THEN 'checksum_valid_identity_unconfirmed'
    WHEN NOT pe.ean_verified THEN 'invalid_or_missing_gtin_checksum'
    ELSE 'verified'
  END AS review_status,
  pe.fetched_at,
  pe.updated_at
FROM public.product_extractions pe
WHERE pe.ean IS NOT NULL
  AND (
    NOT pe.ean_verified
    OR NOT pe.ean_identity_verified
    OR (pe.global_product_id IS NOT NULL AND NOT pe.ean_identity_verified)
  );

REVOKE ALL ON TABLE public.product_extraction_gtin_identity_review
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.product_extraction_gtin_identity_review TO service_role;

RESET lock_timeout;
RESET statement_timeout;

          AND ean_identity_verified_at IS NOT NULL
          AND ean_identity_verification_source IS NOT NULL
          AND ean_identity_verification_source IN ('independent_reference_match','human_review')
          AND jsonb_typeof(ean_identity_verification_evidence) = 'object'
          AND ean_identity_verification_evidence <> '{}'::jsonb
        )
      );
  END IF;
END
$constraint$;

CREATE OR REPLACE FUNCTION public.sync_product_global_identity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_gtin text;
  v_gtin14_key text;
  v_global_product_id uuid;
  v_candidate_id uuid;
  v_brand_norm text;
  v_name_norm text;
  v_candidate_key text;
  v_reference_gtin text;
BEGIN
  -- A changed GTIN invalidates an earlier product-to-GTIN decision. It must be
  -- independently re-verified in a separate operation against the new value.
  IF TG_OP = 'UPDATE' AND NEW.ean IS DISTINCT FROM OLD.ean THEN
    NEW.ean_identity_verified := false;
    NEW.ean_identity_verified_at := NULL;
    NEW.ean_identity_verification_source := NULL;
    NEW.ean_identity_verification_evidence := '{}'::jsonb;
  END IF;

  -- Preserve the legacy field's narrow meaning: checksum-valid, not identity-valid.
  NEW.ean_verified := COALESCE(public.is_valid_global_gtin(NEW.ean), false);

  IF NEW.ean_identity_verified THEN
    IF NOT NEW.ean_verified
       OR NEW.ean_identity_verified_at IS NULL
       OR NEW.ean_identity_verification_source IS NULL
       OR NEW.ean_identity_verification_source NOT IN ('independent_reference_match','human_review')
       OR jsonb_typeof(NEW.ean_identity_verification_evidence) <> 'object'
       OR NEW.ean_identity_verification_evidence = '{}'::jsonb THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'product-to-GTIN identity verification requires checksum-valid GTIN and auditable proof metadata';
    END IF;

    IF NEW.ean_identity_verification_source = 'independent_reference_match' THEN
      v_reference_gtin := NULLIF(btrim(NEW.ean_identity_verification_evidence->>'reference_gtin'), '');
      IF NULLIF(btrim(NEW.ean_identity_verification_evidence->>'reference_url'), '') IS NULL
         OR NEW.ean_identity_verification_evidence->>'reference_url' !~* '^https?://'
         OR NOT public.is_valid_global_gtin(v_reference_gtin)
         OR lpad(v_reference_gtin,14,'0') <> lpad(NEW.ean,14,'0') THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'independent reference proof must include an HTTP(S) reference URL and the same canonical GTIN';
      END IF;
    ELSIF NEW.ean_identity_verification_source = 'human_review' THEN
      IF NULLIF(btrim(NEW.ean_identity_verification_evidence->>'review_id'), '') IS NULL
         OR NULLIF(btrim(NEW.ean_identity_verification_evidence->>'review_reason'), '') IS NULL THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'human review proof must include review_id and review_reason';
      END IF;
    END IF;

    v_gtin := NEW.ean;
  ELSE
    v_gtin := NULL;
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
$function$;

DROP TRIGGER IF EXISTS product_extractions_global_identity_trigger
  ON public.product_extractions;

CREATE TRIGGER product_extractions_global_identity_trigger
BEFORE INSERT OR UPDATE OF
  ean, ean_verified, ean_identity_verified, name, brand
ON public.product_extractions
FOR EACH ROW
EXECUTE FUNCTION public.sync_product_global_identity();

CREATE OR REPLACE FUNCTION public.verify_product_gtin_identity(
  p_url text,
  p_verification_source text,
  p_evidence jsonb
)
RETURNS TABLE (
  url text,
  ean text,
  global_product_id uuid,
  identity_status text
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_row public.product_extractions%ROWTYPE;
BEGIN
  IF NULLIF(btrim(p_url), '') IS NULL THEN
    RAISE EXCEPTION 'product URL is required';
  END IF;
  IF p_verification_source NOT IN ('independent_reference_match','human_review') THEN
    RAISE EXCEPTION 'unsupported product-to-GTIN verification source';
  END IF;
  IF p_evidence IS NULL OR jsonb_typeof(p_evidence) <> 'object' OR p_evidence = '{}'::jsonb THEN
    RAISE EXCEPTION 'auditable proof evidence is required';
  END IF;

  SELECT pe.* INTO v_row
  FROM public.product_extractions pe
  WHERE pe.url = p_url
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction not found for URL';
  END IF;
  IF NOT public.is_valid_global_gtin(v_row.ean) THEN
    RAISE EXCEPTION 'product has no checksum-valid GTIN to verify';
  END IF;

  UPDATE public.product_extractions pe
  SET ean_identity_verified = true,
      ean_identity_verified_at = clock_timestamp(),
      ean_identity_verification_source = p_verification_source,
      ean_identity_verification_evidence = p_evidence,
      updated_at = clock_timestamp()
  WHERE pe.id = v_row.id
  RETURNING pe.* INTO v_row;

  RETURN QUERY SELECT v_row.url, v_row.ean, v_row.global_product_id, v_row.identity_status;
END;
$function$;

REVOKE ALL ON FUNCTION public.verify_product_gtin_identity(text,text,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_product_gtin_identity(text,text,jsonb)
  TO service_role;

-- Rebuild dependent views so checksum-valid but identity-unverified legacy rows
-- cannot contribute to cross-store attributes or appear as trusted product offers.
DO $views$
DECLARE
  v_definition text;
BEGIN
  SELECT pg_get_viewdef('public.global_product_attribute_consensus'::regclass, true)
  INTO v_definition;
  IF position('pe.ean_verified = true AND is_valid_global_gtin(pe.ean)' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_attribute_consensus definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'pe.ean_verified = true AND is_valid_global_gtin(pe.ean)',
    'pe.ean_identity_verified = true AND pe.ean_verified = true AND is_valid_global_gtin(pe.ean)'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_attribute_consensus WITH (security_invoker = true) AS ' || v_definition;

  SELECT pg_get_viewdef('public.product_extractions_enriched'::regclass, true)
  INTO v_definition;
  IF position('pe.global_product_id,' IN v_definition) = 0
     OR position('pe.identity_status,' IN v_definition) = 0
     OR position('pe.price_observation_status,' IN v_definition) = 0
     OR position('pe.ean_verified = true' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'product_extractions_enriched definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'pe.global_product_id,',
    'CASE WHEN pe.ean_identity_verified THEN pe.global_product_id ELSE NULL::uuid END AS global_product_id,'
  );
  v_definition := replace(
    v_definition,
    'pe.identity_status,',
    'CASE
       WHEN pe.ean_identity_verified THEN pe.identity_status
       WHEN pe.global_product_id IS NOT NULL THEN ''legacy_gtin_checksum_only''
       WHEN pe.ean_verified THEN ''gtin_checksum_only''
       ELSE pe.identity_status
     END AS identity_status,'
  );
  v_definition := replace(
    v_definition,
    'pe.identity_confidence,',
    'CASE WHEN pe.ean_identity_verified THEN pe.identity_confidence ELSE 0::numeric END AS identity_confidence,'
  );
  v_definition := replace(
    v_definition,
    'COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence',
    'COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence,
    pe.ean_identity_verified,
    pe.ean_identity_verified_at,
    pe.ean_identity_verification_source,
    pe.ean_identity_verification_evidence'
  );
  v_definition := replace(
    v_definition,
    'pe.ean_verified = true',
    'pe.ean_identity_verified = true AND pe.ean_verified = true'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.product_extractions_enriched WITH (security_invoker = true) AS ' || v_definition;

  SELECT pg_get_viewdef('public.global_product_offers'::regclass, true)
  INTO v_definition;
  IF position('JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_offers definition changed; review this migration before applying';
  END IF;
  v_definition := replace(
    v_definition,
    'JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id',
    'JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id AND pe.ean_identity_verified = true'
  );
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_offers WITH (security_invoker = true) AS ' || v_definition;
END;
$views$;

CREATE OR REPLACE VIEW public.product_extraction_gtin_identity_review
WITH (security_invoker = true)
AS
SELECT
  pe.id AS product_extraction_id,
  pe.url,
  pe.domain,
  pe.name,
  pe.brand,
  pe.ean,
  pe.ean_verified AS checksum_valid,
  pe.ean_identity_verified AS product_identity_verified,
  pe.ean_identity_verified_at,
  pe.ean_identity_verification_source,
  pe.ean_identity_verification_evidence,
  pe.global_product_id AS legacy_or_confirmed_global_product_id,
  pe.identity_status,
  CASE
    WHEN pe.global_product_id IS NOT NULL AND NOT pe.ean_identity_verified THEN 'legacy_checksum_only_global_link'
    WHEN pe.ean_verified AND NOT pe.ean_identity_verified THEN 'checksum_valid_identity_unconfirmed'
    WHEN NOT pe.ean_verified THEN 'invalid_or_missing_gtin_checksum'
    ELSE 'verified'
  END AS review_status,
  pe.fetched_at,
  pe.updated_at
FROM public.product_extractions pe
WHERE pe.ean IS NOT NULL
  AND (
    NOT pe.ean_verified
    OR NOT pe.ean_identity_verified
    OR (pe.global_product_id IS NOT NULL AND NOT pe.ean_identity_verified)
  );

REVOKE ALL ON TABLE public.product_extraction_gtin_identity_review
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.product_extraction_gtin_identity_review TO service_role;

RESET lock_timeout;
RESET statement_timeout;
