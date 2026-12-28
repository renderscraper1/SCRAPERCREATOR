-- Separate GTIN checksum validity from product-to-GTIN identity verification.
-- Legacy global links are retained for audit but hidden from trusted global views
-- until the product-to-GTIN relationship is independently verified.
SET lock_timeout = '1500ms';
SET statement_timeout = '20s';

ALTER TABLE public.product_extractions
  ADD COLUMN IF NOT EXISTS ean_identity_verified boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS ean_identity_verified_at timestamptz,
  ADD COLUMN IF NOT EXISTS ean_identity_verification_source text,
  ADD COLUMN IF NOT EXISTS ean_identity_verification_evidence jsonb NOT NULL DEFAULT '{}'::jsonb;

COMMENT ON COLUMN public.product_extractions.ean_verified IS
  'GTIN check-digit validity only; not proof that the GTIN belongs to this product.';
COMMENT ON COLUMN public.product_extractions.ean_identity_verified IS
  'Independent product-to-GTIN identity verification. Only verified rows may link to global_products.';
COMMENT ON COLUMN public.product_extractions.ean_identity_verification_source IS
  'Accepted proof source: independent_reference_match or human_review.';
COMMENT ON COLUMN public.product_extractions.ean_identity_verification_evidence IS
  'Auditable product-to-GTIN proof metadata. Do not store raw HTML or secrets here.';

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
          AND ean !~ '^0+$'
          AND ean_identity_verified_at IS NOT NULL
          AND ean_identity_verification_source IS NOT NULL
          AND ean_identity_verification_source IN ('independent_reference_match', 'human_review')
          AND jsonb_typeof(ean_identity_verification_evidence) = 'object'
          AND ean_identity_verification_evidence <> '{}'::jsonb
        )
      );
  END IF;
END
$constraint$;


-- Keep a durable audit record when a previously linked product changes identity.
-- This table is intentionally append-only for service_role: history is not a
-- current global identity and must never be used by trusted offer views.
CREATE TABLE IF NOT EXISTS public.product_global_identity_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_extraction_id uuid NOT NULL
    REFERENCES public.product_extractions(id) ON DELETE RESTRICT,
  previous_global_product_id uuid NOT NULL
    REFERENCES public.global_products(id) ON DELETE RESTRICT,
  previous_ean text,
  previous_ean_verified boolean NOT NULL,
  previous_ean_identity_verified boolean NOT NULL,
  previous_ean_identity_verified_at timestamptz,
  previous_ean_identity_verification_source text,
  previous_ean_identity_verification_evidence jsonb NOT NULL DEFAULT '{}'::jsonb,
  previous_name text,
  previous_brand text,
  previous_identity_status text,
  previous_identity_confidence numeric,
  current_ean text,
  current_name text,
  current_brand text,
  change_reason text NOT NULL
    CHECK (change_reason IN ('identity_attributes_changed', 'identity_verification_revoked')),
  changed_fields text[] NOT NULL,
  changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  changed_by_role text NOT NULL DEFAULT current_user
);

CREATE INDEX IF NOT EXISTS product_global_identity_history_extraction_idx
  ON public.product_global_identity_history(product_extraction_id, changed_at DESC);

ALTER TABLE public.product_global_identity_history ENABLE ROW LEVEL SECURITY;

-- RLS is intentionally explicit: service_role can read/append history without
-- granting any table access to client roles or UPDATE/DELETE capability.
DROP POLICY IF EXISTS product_global_identity_history_service_role_select
  ON public.product_global_identity_history;
CREATE POLICY product_global_identity_history_service_role_select
  ON public.product_global_identity_history
  FOR SELECT TO service_role
  USING (true);

DROP POLICY IF EXISTS product_global_identity_history_service_role_insert
  ON public.product_global_identity_history;
CREATE POLICY product_global_identity_history_service_role_insert
  ON public.product_global_identity_history
  FOR INSERT TO service_role
  WITH CHECK (true);

REVOKE ALL ON TABLE public.product_global_identity_history
  FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON TABLE public.product_global_identity_history TO service_role;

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
  v_identity_attributes_changed boolean := false;
  v_identity_proof_revoked boolean := false;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    v_identity_attributes_changed :=
      NEW.ean IS DISTINCT FROM OLD.ean
      OR NEW.name IS DISTINCT FROM OLD.name
      OR NEW.brand IS DISTINCT FROM OLD.brand;

    v_identity_proof_revoked :=
      NOT v_identity_attributes_changed
      AND OLD.ean_identity_verified IS TRUE
      AND COALESCE(NEW.ean_identity_verified, false) IS FALSE;

    -- Snapshot the previous association before it is removed from the current
    -- row. A historic link is retained for audit, never promoted as current.
    IF OLD.global_product_id IS NOT NULL
       AND (v_identity_attributes_changed OR v_identity_proof_revoked) THEN
      INSERT INTO public.product_global_identity_history (
        product_extraction_id,
        previous_global_product_id,
        previous_ean,
        previous_ean_verified,
        previous_ean_identity_verified,
        previous_ean_identity_verified_at,
        previous_ean_identity_verification_source,
        previous_ean_identity_verification_evidence,
        previous_name,
        previous_brand,
        previous_identity_status,
        previous_identity_confidence,
        current_ean,
        current_name,
        current_brand,
        change_reason,
        changed_fields,
        changed_by_role
      ) VALUES (
        OLD.id,
        OLD.global_product_id,
        OLD.ean,
        COALESCE(OLD.ean_verified, false),
        COALESCE(OLD.ean_identity_verified, false),
        OLD.ean_identity_verified_at,
        OLD.ean_identity_verification_source,
        COALESCE(OLD.ean_identity_verification_evidence, '{}'::jsonb),
        OLD.name,
        OLD.brand,
        OLD.identity_status,
        OLD.identity_confidence,
        NEW.ean,
        NEW.name,
        NEW.brand,
        CASE
          WHEN v_identity_attributes_changed THEN 'identity_attributes_changed'
          ELSE 'identity_verification_revoked'
        END,
        ARRAY_REMOVE(ARRAY[
          CASE WHEN NEW.ean IS DISTINCT FROM OLD.ean THEN 'ean'::text END,
          CASE WHEN NEW.name IS DISTINCT FROM OLD.name THEN 'name'::text END,
          CASE WHEN NEW.brand IS DISTINCT FROM OLD.brand THEN 'brand'::text END,
          CASE WHEN v_identity_proof_revoked THEN 'ean_identity_verified'::text END
        ], NULL),
        current_user::text
      );
    END IF;

    IF v_identity_attributes_changed OR v_identity_proof_revoked THEN
      -- A change in identity data or an explicit proof revocation invalidates
      -- the current association. The old one remains in the history table.
      NEW.ean_identity_verified := false;
      NEW.ean_identity_verified_at := NULL;
      NEW.ean_identity_verification_source := NULL;
      NEW.ean_identity_verification_evidence := '{}'::jsonb;
      NEW.global_product_id := NULL;
    END IF;
  END IF;

  -- This field remains solely about check-digit validity.
  NEW.ean_verified := COALESCE(public.is_valid_global_gtin(NEW.ean), false);

  IF NEW.ean_identity_verified THEN
    IF NOT NEW.ean_verified
       OR NEW.ean !~ '^[0-9]{12,14}$'
       OR NEW.ean ~ '^0+$'
       OR NEW.ean_identity_verified_at IS NULL
       OR NEW.ean_identity_verification_source IS NULL
       OR NEW.ean_identity_verification_source NOT IN ('independent_reference_match', 'human_review')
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
         OR v_reference_gtin ~ '^0+$'
         OR lpad(v_reference_gtin, 14, '0') <> lpad(NEW.ean, 14, '0')
         OR NULLIF(btrim(NEW.name), '') IS NULL
         OR NULLIF(btrim(NEW.ean_identity_verification_evidence->>'reference_name'), '') IS NULL
         OR public.normalize_product_identity(NEW.ean_identity_verification_evidence->>'reference_name')
              <> public.normalize_product_identity(NEW.name) THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'independent reference proof requires an HTTP(S) URL, same canonical GTIN and matching normalized product name';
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
    v_gtin14_key := lpad(v_gtin, 14, '0');

    INSERT INTO public.global_products(gtin, gtin14_key, name, brand)
    VALUES (v_gtin, v_gtin14_key, NULLIF(NEW.name, ''), NULLIF(NEW.brand, ''))
    ON CONFLICT (gtin14_key) DO UPDATE
      SET name = COALESCE(NULLIF(public.global_products.name, ''), EXCLUDED.name),
          brand = COALESCE(NULLIF(public.global_products.brand, ''), EXCLUDED.brand),
          last_seen_at = now(),
          updated_at = now()
    RETURNING id INTO v_global_product_id;

    NEW.global_product_id := v_global_product_id;
    NEW.identity_candidate_id := NULL;
    NEW.identity_status := 'gtin_confirmed';
    NEW.identity_confidence := 0.995;
    RETURN NEW;
  END IF;

  -- Routine enrichment updates often list the identity columns in SET even
  -- when the values are unchanged. Preserve existing legacy associations in
  -- that case, while keeping their ean_identity_verified flag false.
  IF TG_OP = 'UPDATE'
     AND NOT v_identity_attributes_changed
     AND NOT v_identity_proof_revoked
     AND OLD.global_product_id IS NOT NULL THEN
    NEW.global_product_id := OLD.global_product_id;
    NEW.identity_candidate_id := OLD.identity_candidate_id;
    NEW.identity_status := OLD.identity_status;
    NEW.identity_confidence := OLD.identity_confidence;
    RETURN NEW;
  END IF;

  -- Unverified GTINs are not merged globally. Keep only a provisional
  -- exact normalized brand+name candidate, as in the previous identity logic.
  v_brand_norm := public.normalize_product_identity(NEW.brand);
  v_name_norm := public.normalize_product_identity(NEW.name);

  IF length(v_brand_norm) >= 2 AND length(v_name_norm) >= 8 THEN
    v_candidate_key := md5(v_brand_norm || chr(31) || v_name_norm);

    INSERT INTO public.product_identity_candidates(
      candidate_key, normalized_brand, normalized_name, sample_brand, sample_name
    )
    VALUES (
      v_candidate_key, v_brand_norm, v_name_norm, NULLIF(NEW.brand, ''), NULLIF(NEW.name, '')
    )
    ON CONFLICT (candidate_key) DO UPDATE
      SET sample_brand = COALESCE(NULLIF(public.product_identity_candidates.sample_brand, ''), EXCLUDED.sample_brand),
          sample_name = COALESCE(NULLIF(public.product_identity_candidates.sample_name, ''), EXCLUDED.sample_name),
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

REVOKE ALL ON FUNCTION public.sync_product_global_identity() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sync_product_global_identity() TO service_role;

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
  IF p_verification_source IS NULL
     OR p_verification_source NOT IN ('independent_reference_match', 'human_review') THEN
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
  IF NOT public.is_valid_global_gtin(v_row.ean) OR v_row.ean ~ '^0+$' THEN
    RAISE EXCEPTION 'product has no eligible checksum-valid GTIN to verify';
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

REVOKE ALL ON FUNCTION public.verify_product_gtin_identity(text, text, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_product_gtin_identity(text, text, jsonb)
  TO service_role;

-- Keep the confirmed attribute consensus limited to independently verified identities.
-- Stage 1 keeps the legacy catalog online while exposing parallel trusted views.
-- Existing global_product_id values remain visible in legacy views, but are
-- explicitly marked as checksum-only until independently verified.
DO $views$
DECLARE
  v_definition text;
  v_trusted_definition text;
BEGIN
  -- Proof-only consensus is parallel to, never a replacement for, legacy consensus.
  SELECT pg_get_viewdef('public.global_product_attribute_consensus'::regclass, true)
  INTO v_definition;
  IF position('pe.ean_verified = true AND is_valid_global_gtin(pe.ean)' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_attribute_consensus definition changed; review this migration before applying';
  END IF;
  v_trusted_definition := replace(
    v_definition,
    'pe.ean_verified = true AND is_valid_global_gtin(pe.ean)',
    'pe.ean_identity_verified = true AND pe.ean_verified = true AND is_valid_global_gtin(pe.ean)'
  );
  IF position('pe.ean_identity_verified = true' IN v_trusted_definition) = 0 THEN
    RAISE EXCEPTION 'could not apply identity-proof filter to trusted attribute consensus';
  END IF;
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_attribute_consensus_trusted WITH (security_invoker = true) AS '
    || v_trusted_definition;

  -- The canonical enriched view remains byte-for-byte in its original contract.
  -- A separate sidecar carries an explicit trust label and proof evidence.
  SELECT pg_get_viewdef('public.product_extractions_enriched'::regclass, true)
  INTO v_definition;
  IF position('pe.global_product_id,' IN v_definition) = 0
     OR position('pe.identity_status,' IN v_definition) = 0
     OR position('pe.identity_confidence,' IN v_definition) = 0
     OR position('pe.ean_verified = true' IN v_definition) = 0
     OR position('category_hint_evidence_confidence' IN v_definition) = 0
     OR position('LEFT JOIN global_product_attribute_consensus c' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'product_extractions_enriched definition changed; review this migration before applying';
  END IF;

  v_trusted_definition := replace(
    v_definition,
    'LEFT JOIN global_product_attribute_consensus c',
    'LEFT JOIN global_product_attribute_consensus_trusted c'
  );
  v_trusted_definition := replace(
    v_trusted_definition,
    'AND pe.ean_verified = true',
    'AND pe.ean_identity_verified = true AND pe.ean_verified = true'
  );
  v_trusted_definition := replace(
    v_trusted_definition,
    'pe.global_product_id,',
    'CASE WHEN pe.ean_identity_verified THEN pe.global_product_id ELSE NULL::uuid END AS global_product_id,'
  );
  IF position('CASE WHEN pe.ean_identity_verified THEN pe.global_product_id ELSE NULL::uuid END AS global_product_id' IN v_trusted_definition) = 0
     OR position('pe.ean_identity_verified = true' IN v_trusted_definition) = 0 THEN
    RAISE EXCEPTION 'could not apply identity-proof filter and legacy masking to trusted enriched view';
  END IF;
  EXECUTE 'CREATE OR REPLACE VIEW public.product_extractions_enriched_trusted WITH (security_invoker = true) AS '
    || v_trusted_definition;

  EXECUTE $legacy_enriched$
    CREATE OR REPLACE VIEW public.product_extractions_enriched_legacy
    WITH (security_invoker = true)
    AS
    SELECT pe.*,
      CASE
        WHEN p.ean_identity_verified THEN p.identity_status
        WHEN pe.global_product_id IS NOT NULL THEN 'legacy_gtin_checksum_only'
        WHEN p.ean_verified THEN 'gtin_checksum_only'
        ELSE p.identity_status
      END AS product_identity_status,
      p.ean_identity_verified,
      p.ean_identity_verified_at,
      p.ean_identity_verification_source,
      p.ean_identity_verification_evidence
    FROM public.product_extractions_enriched pe
    JOIN public.product_extractions p ON p.id=pe.id
  $legacy_enriched$;

  -- Trusted offers only join proof-filtered enriched rows.
  SELECT pg_get_viewdef('public.global_product_offers'::regclass, true)
  INTO v_definition;
  IF position('JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'global_product_offers definition changed; review this migration before applying';
  END IF;
  v_trusted_definition := replace(
    v_definition,
    'JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id',
    'JOIN product_extractions_enriched_trusted pe ON pe.global_product_id = gp.id'
  );
  IF position('product_extractions_enriched_trusted' IN v_trusted_definition) = 0 THEN
    RAISE EXCEPTION 'could not create trusted global product offers view';
  END IF;
  EXECUTE 'CREATE OR REPLACE VIEW public.global_product_offers_trusted WITH (security_invoker = true) AS '
    || v_trusted_definition;

  EXECUTE $legacy_offers$
    CREATE OR REPLACE VIEW public.global_product_offers_legacy
    WITH (security_invoker = true)
    AS
    SELECT o.*,
      pe.product_identity_status,
      pe.ean_identity_verified AS product_identity_verified
    FROM public.global_product_offers o
    JOIN public.product_extractions_enriched_legacy pe ON pe.id=o.product_extraction_id
  $legacy_offers$;
END;
$views$;

REVOKE ALL ON TABLE
  public.global_product_attribute_consensus_trusted,
  public.product_extractions_enriched_trusted,
  public.global_product_offers_trusted,
  public.product_extractions_enriched_legacy,
  public.global_product_offers_legacy
FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE
  public.global_product_attribute_consensus_trusted,
  public.product_extractions_enriched_trusted,
  public.global_product_offers_trusted,
  public.product_extractions_enriched_legacy,
  public.global_product_offers_legacy
TO service_role;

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
