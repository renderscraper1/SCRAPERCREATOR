-- GTIN checksum and product identity must remain separate.
DO $test$
DECLARE
  legacy_id uuid;
  legacy_global_id uuid;
  enriched_global_id uuid;
  enriched_status text;
  identity_verified boolean;
  offers_count integer;
  v_review_status text;
  new_global_id uuid;
  new_ean text;
BEGIN
  SELECT pe.id,pe.global_product_id
  INTO legacy_id,legacy_global_id
  FROM public.product_extractions pe
  WHERE pe.url='https://legacy-shop.example/product/dove-400';

  IF legacy_id IS NULL OR legacy_global_id IS NULL THEN
    RAISE EXCEPTION 'fixture failed to create legacy checksum-only global identity';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.gtin_identity_fixture_baseline b
    WHERE b.url='https://legacy-shop.example/product/dove-400'
      AND b.global_product_id=legacy_global_id
  ) THEN
    RAISE EXCEPTION 'baseline did not capture the legacy global product link';
  END IF;

  SELECT global_product_id
  INTO enriched_global_id
  FROM public.product_extractions_enriched
  WHERE url='https://legacy-shop.example/product/dove-400';

  IF enriched_global_id IS DISTINCT FROM legacy_global_id THEN
    RAISE EXCEPTION 'legacy compatibility view changed global_product_id: expected %, got %',
      legacy_global_id,enriched_global_id;
  END IF;

  SELECT product_identity_status,ean_identity_verified
  INTO enriched_status,identity_verified
  FROM public.product_extractions_enriched_legacy
  WHERE url='https://legacy-shop.example/product/dove-400';

  IF enriched_status IS DISTINCT FROM 'legacy_gtin_checksum_only'
     OR identity_verified IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'legacy enriched sidecar must label checksum-only link and keep proof false; status %, verified %',
      enriched_status,identity_verified;
  END IF;

  SELECT count(*) INTO offers_count
  FROM public.global_product_offers
  WHERE url='https://legacy-shop.example/product/dove-400';

  IF offers_count <> 1 THEN
    RAISE EXCEPTION 'legacy compatibility view must preserve the existing offer';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.global_product_offers_legacy
    WHERE url='https://legacy-shop.example/product/dove-400'
      AND product_identity_verified IS FALSE
      AND product_identity_status='legacy_gtin_checksum_only'
  ) THEN
    RAISE EXCEPTION 'legacy offer must be explicitly marked unverified';
  END IF;

  SELECT global_product_id,identity_status
  INTO enriched_global_id,enriched_status
  FROM public.product_extractions_enriched_trusted
  WHERE url='https://legacy-shop.example/product/dove-400';

  IF enriched_global_id IS NOT NULL THEN
    RAISE EXCEPTION 'trusted enriched view must mask checksum-only legacy links';
  END IF;

  SELECT count(*) INTO offers_count
  FROM public.global_product_offers_trusted
  WHERE url='https://legacy-shop.example/product/dove-400';

  IF offers_count <> 0 THEN
    RAISE EXCEPTION 'checksum-only legacy links must not appear in trusted offers';
  END IF;

  SELECT v.review_status INTO v_review_status
  FROM public.product_extraction_gtin_identity_review v
  WHERE v.url='https://legacy-shop.example/product/dove-400';

  IF v_review_status <> 'legacy_checksum_only_global_link' THEN
    RAISE EXCEPTION 'legacy checksum-only link must appear in identity review';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.global_product_attribute_consensus_trusted
    WHERE global_product_id=legacy_global_id
  ) THEN
    RAISE EXCEPTION 'unverified legacy link must not contribute to trusted cross-store consensus';
  END IF;
END;
$test$;


-- A routine enrichment update may name identity columns in SET without
-- changing their values. That must not erase an existing legacy association.
SET ROLE service_role;
UPDATE public.product_extractions
SET ean=ean,
    ean_verified=ean_verified,
    ean_identity_verified=ean_identity_verified,
    name=name,
    brand=brand
WHERE url='https://legacy-shop.example/product/dove-400';
RESET ROLE;

DO $test$
DECLARE
  expected_global_id uuid;
  current_global_id uuid;
  offers_count integer;
  history_count integer;
  proof_value boolean;
BEGIN
  SELECT global_product_id INTO expected_global_id
  FROM public.gtin_identity_fixture_baseline
  WHERE url='https://legacy-shop.example/product/dove-400';
  SELECT global_product_id,ean_identity_verified
  INTO current_global_id,proof_value
  FROM public.product_extractions
  WHERE url='https://legacy-shop.example/product/dove-400';

  SELECT count(*) INTO offers_count
  FROM public.global_product_offers
  WHERE url='https://legacy-shop.example/product/dove-400';
  SELECT count(*) INTO history_count
  FROM public.product_global_identity_history
  WHERE product_extraction_id=(
    SELECT id FROM public.product_extractions
    WHERE url='https://legacy-shop.example/product/dove-400'
  );

  IF current_global_id IS DISTINCT FROM expected_global_id
     OR proof_value IS DISTINCT FROM false
     OR offers_count <> 1
     OR history_count <> 0 THEN
    RAISE EXCEPTION 'routine enrichment must preserve the legacy link and offer without creating history; link %, offer count %, history count %, verified %',
      current_global_id,offers_count,history_count,proof_value;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.product_extractions_enriched_legacy
    WHERE url='https://legacy-shop.example/product/dove-400'
      AND product_identity_status='legacy_gtin_checksum_only'
      AND ean_identity_verified IS FALSE
  ) THEN
    RAISE EXCEPTION 'retained legacy association must remain explicitly marked unverified';
  END IF;
END;
$test$;

-- A real EAN change archives the old link and removes it from current offers.
SET ROLE service_role;
UPDATE public.product_extractions
SET ean='8445290114174'
WHERE url='https://legacy-shop.example/product/dove-400';
RESET ROLE;

DO $test$
DECLARE
  legacy_id uuid;
  legacy_global_id uuid;
  current_global_id uuid;
  offers_count integer;
BEGIN
  SELECT pe.id,b.global_product_id
  INTO legacy_id,legacy_global_id
  FROM public.gtin_identity_fixture_baseline b
  JOIN public.product_extractions pe ON pe.url=b.url
  WHERE b.url='https://legacy-shop.example/product/dove-400';

  SELECT global_product_id INTO current_global_id
  FROM public.product_extractions
  WHERE id=legacy_id;
  SELECT count(*) INTO offers_count
  FROM public.global_product_offers
  WHERE url='https://legacy-shop.example/product/dove-400';

  IF current_global_id IS NOT NULL OR offers_count <> 0 THEN
    RAISE EXCEPTION 'changed identity must not continue presenting the prior global link or offer as current';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.product_global_identity_history
    WHERE product_extraction_id=legacy_id
      AND previous_global_product_id=legacy_global_id
      AND previous_ean='7791293051017'
      AND previous_name='Dove Bond Intense Repair 400 Ml'
      AND previous_brand='Dove'
      AND previous_ean_identity_verified IS FALSE
      AND current_ean='8445290114174'
      AND change_reason='identity_attributes_changed'
      AND changed_fields @> ARRAY['ean']::text[]
      AND changed_by_role='service_role'
  ) THEN
    RAISE EXCEPTION 'changed legacy association was not preserved as an auditable historical record';
  END IF;
END;
$test$;

-- Verify the operational role can read retained history under RLS.
SET ROLE service_role;
DO $test$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM public.product_global_identity_history
    WHERE previous_ean='7791293051017'
      AND current_ean='8445290114174'
      AND changed_by_role='service_role'
  ) THEN
    RAISE EXCEPTION 'service_role must be able to read the retained identity history under RLS';
  END IF;
END;
$test$;
RESET ROLE;

-- A valid check digit is not enough to create a global identity.
INSERT INTO public.product_extractions(url,domain,ean,ean_verified,name,brand)
VALUES (
  'https://new-shop.example/product/nescafe-gold',
  'new-shop.example','8445290114174',true,
  'Nescafe Cafe Gold Intenso 250 G','Nescafe'
);

DO $test$
DECLARE
  checksum_valid boolean;
  identity_verified boolean;
  global_id uuid;
  status_value text;
BEGIN
  SELECT ean_verified,ean_identity_verified,global_product_id,identity_status
  INTO checksum_valid,identity_verified,global_id,status_value
  FROM public.product_extractions
  WHERE url='https://new-shop.example/product/nescafe-gold';

  IF checksum_valid IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'checksum-valid EAN must retain ean_verified=true';
  END IF;
  IF identity_verified IS DISTINCT FROM false OR global_id IS NOT NULL THEN
    RAISE EXCEPTION 'checksum-only EAN must not create a confirmed global identity';
  END IF;
  IF status_value='gtin_confirmed' THEN
    RAISE EXCEPTION 'checksum-only row was incorrectly marked gtin_confirmed';
  END IF;
END;
$test$;


-- An unchanged update on a newly discovered checksum-only row must not
-- create a global link or upgrade its proof status.
SET ROLE service_role;
UPDATE public.product_extractions
SET ean=ean,
    ean_verified=ean_verified,
    name=name,
    brand=brand
WHERE url='https://new-shop.example/product/nescafe-gold';
RESET ROLE;

DO $test$
BEGIN
  IF (SELECT global_product_id FROM public.product_extractions
      WHERE url='https://new-shop.example/product/nescafe-gold') IS NOT NULL
     OR (SELECT ean_identity_verified FROM public.product_extractions
         WHERE url='https://new-shop.example/product/nescafe-gold') IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'routine update must not invent a global identity for an unverified new row';
  END IF;
END;
$test$;

-- The checksum routine can accept an all-zero sequence mathematically;
-- such a placeholder is never eligible for product identity.
INSERT INTO public.product_extractions(url,domain,ean,ean_verified,name,brand)
VALUES (
  'https://zero-code.example/product/placeholder',
  'zero-code.example','0000000000000',true,
  'Placeholder Product','Placeholder'
);

DO $test$
DECLARE
  rejected boolean := false;
BEGIN
  IF (SELECT ean_verified FROM public.product_extractions
      WHERE url='https://zero-code.example/product/placeholder') IS DISTINCT FROM true
     OR (SELECT ean_identity_verified FROM public.product_extractions
         WHERE url='https://zero-code.example/product/placeholder') IS DISTINCT FROM false
     OR (SELECT global_product_id FROM public.product_extractions
         WHERE url='https://zero-code.example/product/placeholder') IS NOT NULL THEN
    RAISE EXCEPTION 'all-zero check-digit sequence must not create product identity';
  END IF;

  BEGIN
    PERFORM *
    FROM public.verify_product_gtin_identity(
      'https://zero-code.example/product/placeholder',
      'human_review',
      jsonb_build_object('review_id','fixture-zero','review_reason','placeholder code')
    );
  EXCEPTION WHEN raise_exception THEN
    rejected := true;
  END;
  IF NOT rejected THEN RAISE EXCEPTION 'expected all-zero GTIN to be rejected'; END IF;
END;
$test$;

-- An independently labelled reference with the same GTIN but a mismatching
-- product name must be rejected.
DO $test$
DECLARE
  rejected boolean := false;
BEGIN
  BEGIN
    PERFORM *
    FROM public.verify_product_gtin_identity(
      'https://new-shop.example/product/nescafe-gold',
      'independent_reference_match',
      jsonb_build_object(
        'reference_url','https://reference.example/products/nescafe-gold',
        'reference_gtin','8445290114174',
        'reference_name','Another Unrelated Product',
        'reference_id','fixture-negative-name'
      )
    );
  EXCEPTION WHEN check_violation THEN
    rejected := true;
  END;
  IF NOT rejected THEN RAISE EXCEPTION 'expected product-name mismatch to be rejected'; END IF;
END;
$test$;

-- A wrong reference GTIN or non-HTTP reference cannot verify identity.
DO $test$
DECLARE
  rejected boolean := false;
BEGIN
  BEGIN
    PERFORM *
    FROM public.verify_product_gtin_identity(
      'https://new-shop.example/product/nescafe-gold',
      'independent_reference_match',
      jsonb_build_object(
        'reference_url','https://reference.example/products/nescafe-gold',
        'reference_gtin','1234567890123',
        'reference_name','Nescafe Cafe Gold Intenso 250 G'
      )
    );
  EXCEPTION WHEN check_violation THEN
    rejected := true;
  END;
  IF NOT rejected THEN RAISE EXCEPTION 'expected invalid reference GTIN to be rejected'; END IF;
END;
$test$;

DO $test$
DECLARE
  rejected boolean := false;
BEGIN
  BEGIN
    PERFORM *
    FROM public.verify_product_gtin_identity(
      'https://new-shop.example/product/nescafe-gold',
      'independent_reference_match',
      jsonb_build_object(
        'reference_url','javascript:alert(1)',
        'reference_gtin','8445290114174',
        'reference_name','Nescafe Cafe Gold Intenso 250 G'
      )
    );
  EXCEPTION WHEN check_violation THEN
    rejected := true;
  END;
  IF NOT rejected THEN RAISE EXCEPTION 'expected non-HTTP reference URL to be rejected'; END IF;
END;
$test$;

-- Only a matching independent reference can promote the identity.
SET ROLE service_role;
SELECT *
FROM public.verify_product_gtin_identity(
  'https://new-shop.example/product/nescafe-gold',
  'independent_reference_match',
  jsonb_build_object(
    'reference_url','https://reference.example/products/nescafe-gold',
    'reference_gtin','8445290114174',
    'reference_name','Nescafe Cafe Gold Intenso 250 G',
    'reference_id','fixture-positive-1'
  )
);
RESET ROLE;

DO $test$
DECLARE
  checksum_valid boolean;
  identity_verified boolean;
  global_id uuid;
  status_value text;
  offers_count integer;
BEGIN
  SELECT ean_verified,ean_identity_verified,global_product_id,identity_status
  INTO checksum_valid,identity_verified,global_id,status_value
  FROM public.product_extractions
  WHERE url='https://new-shop.example/product/nescafe-gold';

  IF checksum_valid IS DISTINCT FROM true OR identity_verified IS DISTINCT FROM true
     OR global_id IS NULL OR status_value <> 'gtin_confirmed' THEN
    RAISE EXCEPTION 'valid independent product-to-GTIN proof did not confirm the global identity';
  END IF;

  SELECT count(*) INTO offers_count
  FROM public.global_product_offers
  WHERE url='https://new-shop.example/product/nescafe-gold';

  IF offers_count <> 1 OR NOT EXISTS (
    SELECT 1 FROM public.global_product_offers_legacy
    WHERE url='https://new-shop.example/product/nescafe-gold'
      AND product_identity_verified IS TRUE
  ) THEN
    RAISE EXCEPTION 'verified identity must appear in compatibility offers with proof status';
  END IF;

  SELECT count(*) INTO offers_count
  FROM public.global_product_offers_trusted
  WHERE url='https://new-shop.example/product/nescafe-gold';

  IF offers_count <> 1 THEN
    RAISE EXCEPTION 'verified identity must appear in trusted global product offers';
  END IF;
END;
$test$;


-- A routine enrichment refresh preserves an already verified current identity.
SET ROLE service_role;
UPDATE public.product_extractions
SET ean=ean,
    ean_verified=ean_verified,
    ean_identity_verified=ean_identity_verified,
    name=name,
    brand=brand
WHERE url='https://new-shop.example/product/nescafe-gold';
RESET ROLE;

DO $test$
DECLARE
  product_id uuid;
  global_id uuid;
  offers_count integer;
  trusted_count integer;
  history_count integer;
BEGIN
  SELECT id,global_product_id INTO product_id,global_id
  FROM public.product_extractions
  WHERE url='https://new-shop.example/product/nescafe-gold';
  SELECT count(*) INTO offers_count
  FROM public.global_product_offers
  WHERE url='https://new-shop.example/product/nescafe-gold';
  SELECT count(*) INTO trusted_count
  FROM public.global_product_offers_trusted
  WHERE url='https://new-shop.example/product/nescafe-gold';
  SELECT count(*) INTO history_count
  FROM public.product_global_identity_history
  WHERE product_extraction_id=product_id;

  IF global_id IS NULL OR offers_count <> 1 OR trusted_count <> 1 OR history_count <> 0 THEN
    RAISE EXCEPTION 'routine enrichment must preserve verified link and offers; current %, offers %, trusted %, history %',
      global_id,offers_count,trusted_count,history_count;
  END IF;
END;
$test$;

-- Changing the product name invalidates an earlier identity proof too.
SET ROLE service_role;
UPDATE public.product_extractions
SET name='Unrelated Replacement Product'
WHERE url='https://new-shop.example/product/nescafe-gold';
RESET ROLE;

DO $test$
DECLARE
  product_id uuid;
  old_global_id uuid;
  archived_count integer;
  trusted_count integer;
BEGIN
  SELECT id INTO product_id
  FROM public.product_extractions
  WHERE url='https://new-shop.example/product/nescafe-gold';
  SELECT previous_global_product_id INTO old_global_id
  FROM public.product_global_identity_history
  WHERE product_extraction_id=product_id
  ORDER BY changed_at DESC
  LIMIT 1;
  SELECT count(*) INTO archived_count
  FROM public.product_global_identity_history
  WHERE product_extraction_id=product_id
    AND previous_ean='8445290114174'
    AND previous_name='Nescafe Cafe Gold Intenso 250 G'
    AND previous_ean_identity_verified IS TRUE
    AND change_reason='identity_attributes_changed'
    AND changed_by_role='service_role';
  SELECT count(*) INTO trusted_count
  FROM public.global_product_offers_trusted
  WHERE url='https://new-shop.example/product/nescafe-gold';

  IF (SELECT ean_identity_verified FROM public.product_extractions
      WHERE id=product_id) IS DISTINCT FROM false
     OR (SELECT global_product_id FROM public.product_extractions
         WHERE id=product_id) IS NOT NULL
     OR old_global_id IS NULL
     OR archived_count <> 1
     OR trusted_count <> 0 THEN
    RAISE EXCEPTION 'changing product name must revoke proof, archive the previous link, and remove it from trusted offers';
  END IF;
END;
$test$;

-- Re-verify against the new exact product name, then changing the GTIN must
-- invalidate that proof as well.
SET ROLE service_role;
SELECT *
FROM public.verify_product_gtin_identity(
  'https://new-shop.example/product/nescafe-gold',
  'independent_reference_match',
  jsonb_build_object(
    'reference_url','https://reference.example/products/nescafe-gold',
    'reference_gtin','8445290114174',
    'reference_name','Unrelated Replacement Product',
    'reference_id','fixture-positive-2'
  )
);
RESET ROLE;

-- Changing the GTIN invalidates old proof and removes the trusted global link.
SET ROLE service_role;
UPDATE public.product_extractions
SET ean='7791293051017'
WHERE url='https://new-shop.example/product/nescafe-gold';
RESET ROLE;

DO $test$
DECLARE
  checksum_valid boolean;
  identity_verified boolean;
  global_id uuid;
  status_value text;
  offers_count integer;
BEGIN
  SELECT ean_verified,ean_identity_verified,global_product_id,identity_status
  INTO checksum_valid,identity_verified,global_id,status_value
  FROM public.product_extractions
  WHERE url='https://new-shop.example/product/nescafe-gold';

  IF checksum_valid IS DISTINCT FROM true OR identity_verified IS DISTINCT FROM false
     OR global_id IS NOT NULL OR status_value='gtin_confirmed' THEN
    RAISE EXCEPTION 'changing the GTIN must revoke its prior identity proof and global link';
  END IF;

  SELECT count(*) INTO offers_count
  FROM public.global_product_offers
  WHERE url='https://new-shop.example/product/nescafe-gold';

  IF offers_count <> 0 THEN
    RAISE EXCEPTION 'changed, unverified GTIN must not remain in current offers';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.product_global_identity_history h
    JOIN public.product_extractions p ON p.id=h.product_extraction_id
    WHERE p.url='https://new-shop.example/product/nescafe-gold'
      AND h.previous_ean='8445290114174'
      AND h.previous_name='Unrelated Replacement Product'
      AND h.previous_ean_identity_verified IS TRUE
      AND h.current_ean='7791293051017'
      AND h.change_reason='identity_attributes_changed'
      AND h.changed_fields @> ARRAY['ean']::text[]
      AND h.changed_by_role='service_role'
  ) THEN
    RAISE EXCEPTION 'changing the GTIN must retain the previously verified global link in history';
  END IF;
END;
$test$;

DO $test$
BEGIN
  IF has_function_privilege('anon',
       'public.verify_product_gtin_identity(text,text,jsonb)','EXECUTE')
     OR has_function_privilege('authenticated',
       'public.verify_product_gtin_identity(text,text,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'client roles must not execute GTIN identity verification';
  END IF;
  IF NOT has_function_privilege('service_role',
       'public.verify_product_gtin_identity(text,text,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'service_role must be able to execute GTIN identity verification';
  END IF;

  IF has_function_privilege('anon',
       'public.sync_product_global_identity()','EXECUTE')
     OR has_function_privilege('authenticated',
       'public.sync_product_global_identity()','EXECUTE')
     OR NOT has_function_privilege('service_role',
       'public.sync_product_global_identity()','EXECUTE') THEN
    RAISE EXCEPTION 'trigger identity function must be restricted to service_role';
  END IF;

  IF has_table_privilege('anon',
       'public.product_global_identity_history','SELECT')
     OR has_table_privilege('authenticated',
       'public.product_global_identity_history','SELECT')
     OR NOT has_table_privilege('service_role',
       'public.product_global_identity_history','SELECT')
     OR NOT has_table_privilege('service_role',
       'public.product_global_identity_history','INSERT')
     OR has_table_privilege('service_role',
       'public.product_global_identity_history','UPDATE')
     OR has_table_privilege('service_role',
       'public.product_global_identity_history','DELETE') THEN
    RAISE EXCEPTION 'identity history must be readable/appendable only by service_role';
  END IF;
END;
$test$;

SELECT 'checksum-only and independently verified GTIN identity regressions passed' AS result;
