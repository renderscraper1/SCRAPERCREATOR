-- Isolated regression for private multi-field reference labels.
-- Runs only in the disposable database created by scripts/test-product-reference-benchmark-labels.sh.

DO $schema_checks$
DECLARE
  v_table text;
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'product_reference_benchmark_manifests',
    'product_reference_benchmark_pages',
    'product_reference_field_annotations',
    'product_reference_field_labels'
  ] LOOP
    IF NOT (
      SELECT c.relrowsecurity
      FROM pg_class c
      JOIN pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname='private' AND c.relname=v_table
    ) THEN
      RAISE EXCEPTION 'RLS is not enabled on private.%',v_table;
    END IF;

    IF has_table_privilege('anon',format('private.%I',v_table),'SELECT')
       OR has_table_privilege('anon',format('private.%I',v_table),'INSERT')
       OR has_table_privilege('authenticated',format('private.%I',v_table),'SELECT')
       OR has_table_privilege('authenticated',format('private.%I',v_table),'INSERT') THEN
      RAISE EXCEPTION 'Client role can access private.%',v_table;
    END IF;

    IF NOT has_table_privilege('service_role',format('private.%I',v_table),'SELECT')
       OR NOT has_table_privilege('service_role',format('private.%I',v_table),'INSERT') THEN
      RAISE EXCEPTION 'service_role cannot use private.%',v_table;
    END IF;
  END LOOP;

  IF has_schema_privilege('anon','private','USAGE')
     OR has_schema_privilege('authenticated','private','USAGE') THEN
    RAISE EXCEPTION 'Client roles unexpectedly have private schema USAGE';
  END IF;
END;
$schema_checks$;

SET ROLE service_role;

INSERT INTO private.product_reference_benchmark_manifests (
  manifest_key,source_blob_sha,selection_version,selection_sha256,status,
  expected_page_count,expected_domain_count,split_manifest
) VALUES (
  'test-multi-field-v1',
  repeat('a',40),
  1,
  repeat('b',64),
  'candidate',
  1000,
  50,
  '{"train":{"domains":30},"validation":{"domains":10},"holdout":{"domains":10}}'::jsonb
);

INSERT INTO private.product_reference_benchmark_pages (
  manifest_id,normalized_url,reference_url,root_domain,partition_name,
  reference_gtin,variant_review_status,capture_status
)
SELECT
  manifest_id,
  'https://train.example/product-a',
  'https://train.example/product-a',
  'train.example',
  'train',
  '7794626013317',
  'not_reviewed',
  'pending'
FROM private.product_reference_benchmark_manifests
WHERE manifest_key='test-multi-field-v1';

INSERT INTO private.product_reference_benchmark_pages (
  manifest_id,normalized_url,reference_url,root_domain,partition_name,
  reference_gtin,variant_review_status,capture_status
)
SELECT
  manifest_id,
  'https://validation.example/product-b',
  'https://validation.example/product-b',
  'validation.example',
  'validation',
  '7794626013324',
  'not_reviewed',
  'pending'
FROM private.product_reference_benchmark_manifests
WHERE manifest_key='test-multi-field-v1';

INSERT INTO private.product_reference_benchmark_pages (
  manifest_id,normalized_url,reference_url,root_domain,partition_name,
  reference_gtin,variant_review_status,capture_status
)
SELECT
  manifest_id,
  'https://holdout.example/product-c',
  'https://holdout.example/product-c',
  'holdout.example',
  'holdout',
  '7794626013331',
  'not_reviewed',
  'pending'
FROM private.product_reference_benchmark_manifests
WHERE manifest_key='test-multi-field-v1';

-- EAN visibility is a page observation; GTIN identity is an independent identity label.
INSERT INTO private.product_reference_field_annotations (
  page_id,field_name,annotator_id,annotation_round,availability_status,
  observed_value,normalized_value,source_scope,evidence_excerpt,evidence_locator
)
SELECT
  page_id,'ean_visible_on_page','annotator-a',1,'absent_not_published',
  NULL,NULL,'primary_product_page',
  'No product barcode is shown in the inspected product-page evidence.',
  'product-main-content'
FROM private.product_reference_benchmark_pages
WHERE normalized_url='https://train.example/product-a';

INSERT INTO private.product_reference_field_annotations (
  page_id,field_name,annotator_id,annotation_round,availability_status,
  observed_value,normalized_value,source_scope,source_url,evidence_excerpt
)
SELECT
  page_id,'product_gtin_identity','annotator-a',1,'present',
  to_jsonb('7794626013317'::text),to_jsonb('7794626013317'::text),
  'ean_reference_corpus',
  'https://reference.example/gtin/7794626013317',
  'Independently verified GTIN identity label.'
FROM private.product_reference_benchmark_pages
WHERE normalized_url='https://train.example/product-a';

INSERT INTO private.product_reference_field_labels (
  page_id,field_name,availability_status,reference_value,normalized_value,
  source_scope,evidence_excerpt,evidence_locator,annotation_count,
  adjudication_status,adjudicated_at
)
SELECT
  page_id,'ean_visible_on_page','absent_not_published',NULL,NULL,
  'primary_product_page',
  'No product barcode is shown in the inspected product-page evidence.',
  'product-main-content',2,'dual_agreement',now()
FROM private.product_reference_benchmark_pages
WHERE normalized_url='https://train.example/product-a';

INSERT INTO private.product_reference_field_labels (
  page_id,field_name,availability_status,reference_value,normalized_value,
  source_scope,source_url,evidence_excerpt,annotation_count,
  adjudication_status,adjudicated_at
)
SELECT
  page_id,'product_gtin_identity','present',
  to_jsonb('7794626013317'::text),to_jsonb('7794626013317'::text),
  'ean_reference_corpus',
  'https://reference.example/gtin/7794626013317',
  'Independently verified GTIN identity label.',
  2,'dual_agreement',now()
FROM private.product_reference_benchmark_pages
WHERE normalized_url='https://train.example/product-a';

DO $constraint_checks$
DECLARE
  v_manifest_id uuid;
  v_page_id uuid;
BEGIN
  SELECT manifest_id INTO v_manifest_id
  FROM private.product_reference_benchmark_manifests
  WHERE manifest_key='test-multi-field-v1';

  SELECT page_id INTO v_page_id
  FROM private.product_reference_benchmark_pages
  WHERE normalized_url='https://train.example/product-a';

  -- Same canonical URL cannot be inserted twice in one manifest.
  BEGIN
    INSERT INTO private.product_reference_benchmark_pages (
      manifest_id,normalized_url,reference_url,root_domain,partition_name
    ) VALUES (
      v_manifest_id,'https://train.example/product-a','https://train.example/product-a',
      'train.example','train'
    );
    RAISE EXCEPTION 'Expected duplicate canonical URL to be rejected';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;

  -- Same root-domain/product-GTIN pair cannot appear twice in one manifest.
  BEGIN
    INSERT INTO private.product_reference_benchmark_pages (
      manifest_id,normalized_url,reference_url,root_domain,partition_name,reference_gtin
    ) VALUES (
      v_manifest_id,'https://train.example/alias-product-a','https://train.example/alias-product-a',
      'train.example','train','7794626013317'
    );
    RAISE EXCEPTION 'Expected duplicate domain/GTIN to be rejected';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;

  -- A page marked captured must retain final URL, timestamp, hash and an explicit robots allow decision.
  BEGIN
    UPDATE private.product_reference_benchmark_pages
    SET capture_status='captured'
    WHERE page_id=v_page_id;
    RAISE EXCEPTION 'Expected incomplete capture metadata to be rejected';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  BEGIN
    UPDATE private.product_reference_benchmark_pages
    SET capture_status='captured',
        final_url='https://train.example/product-a',
        captured_at=now(),
        http_status=200,
        page_sha256=repeat('c',64),
        robots_status='unknown'
    WHERE page_id=v_page_id;
    RAISE EXCEPTION 'Expected captured page with unknown robots status to be rejected';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  UPDATE private.product_reference_benchmark_pages
  SET capture_status='captured',
      final_url='https://train.example/product-a',
      captured_at=now(),
      http_status=200,
      page_sha256=repeat('c',64),
      robots_status='allowed'
  WHERE page_id=v_page_id;

  -- A present field must carry an observed value.
  BEGIN
    INSERT INTO private.product_reference_field_annotations (
      page_id,field_name,annotator_id,availability_status,observed_value,source_scope
    ) VALUES (
      v_page_id,'brand','annotator-b','present',NULL,'primary_product_page'
    );
    RAISE EXCEPTION 'Expected a present annotation without value to be rejected';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  -- Page-visible EAN availability is a boolean, separate from the GTIN identity.
  BEGIN
    INSERT INTO private.product_reference_field_annotations (
      page_id,field_name,annotator_id,availability_status,observed_value,source_scope
    ) VALUES (
      v_page_id,'ean_visible_on_page','annotator-b','present',
      to_jsonb('yes'::text),'primary_product_page'
    );
    RAISE EXCEPTION 'Expected visible-EAN availability to be a boolean';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  -- The GTIN identity label must not be confused with a page-visible field source.
  BEGIN
    INSERT INTO private.product_reference_field_annotations (
      page_id,field_name,annotator_id,availability_status,observed_value,source_scope
    ) VALUES (
      v_page_id,'product_gtin_identity','annotator-b','present',
      to_jsonb('7794626013317'::text),'primary_product_page'
    );
    RAISE EXCEPTION 'Expected product GTIN identity to require independent source scope';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  BEGIN
    INSERT INTO private.product_reference_field_labels (
      page_id,field_name,availability_status,reference_value,normalized_value,
      source_scope,annotation_count,adjudication_status,adjudicated_at
    ) VALUES (
      v_page_id,'ean_visible_on_page','present',
      to_jsonb('yes'::text),to_jsonb('yes'::text),
      'primary_product_page',2,'dual_agreement',now()
    );
    RAISE EXCEPTION 'Expected visible-EAN label values to be boolean';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  IF NOT EXISTS (
    SELECT 1 FROM private.product_reference_field_labels
    WHERE page_id=v_page_id AND field_name='ean_visible_on_page'
      AND availability_status='absent_not_published'
  ) OR NOT EXISTS (
    SELECT 1 FROM private.product_reference_field_labels
    WHERE page_id=v_page_id AND field_name='product_gtin_identity'
      AND availability_status='present'
  ) THEN
    RAISE EXCEPTION 'Separate EAN visibility and GTIN identity labels were not retained';
  END IF;
END;
$constraint_checks$;

RESET ROLE;

SELECT 'private multi-field reference label schema regression passed' AS result;
