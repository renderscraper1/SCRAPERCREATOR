-- PostgreSQL regression for blind independent reference annotations, adjudication and freezing.
-- Runs in a disposable database after the base labels and annotation-workflow migrations.

DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END;
$roles$;
ALTER ROLE service_role BYPASSRLS;

DO $rpc_permissions$
BEGIN
  IF has_function_privilege('anon',
       'public.record_product_reference_field_annotation(uuid,text,text,smallint,text,jsonb,jsonb,text,text,text,text,text,text,text)',
       'EXECUTE')
     OR has_function_privilege('authenticated',
       'public.record_product_reference_field_annotation(uuid,text,text,smallint,text,jsonb,jsonb,text,text,text,text,text,text,text)',
       'EXECUTE')
     OR has_function_privilege('anon',
       'public.finalize_product_reference_field_label(uuid,text,smallint,text,uuid)',
       'EXECUTE')
     OR has_function_privilege('authenticated',
       'public.freeze_product_reference_benchmark_manifest(uuid,text)',
       'EXECUTE') THEN
    RAISE EXCEPTION 'Client roles can execute a private annotation workflow RPC';
  END IF;
  IF NOT has_function_privilege('service_role',
       'public.record_product_reference_field_annotation(uuid,text,text,smallint,text,jsonb,jsonb,text,text,text,text,text,text,text)',
       'EXECUTE')
     OR NOT has_function_privilege('service_role',
       'public.finalize_product_reference_field_label(uuid,text,smallint,text,uuid)',
       'EXECUTE')
     OR NOT has_function_privilege('service_role',
       'public.freeze_product_reference_benchmark_manifest(uuid,text)',
       'EXECUTE') THEN
    RAISE EXCEPTION 'service_role cannot execute the annotation workflow RPCs';
  END IF;
END;
$rpc_permissions$;

INSERT INTO private.product_reference_benchmark_manifests (
  manifest_key,source_blob_sha,selection_version,selection_sha256,status,
  expected_page_count,expected_domain_count,split_manifest
) VALUES (
  'annotation-workflow-test-v1',
  repeat('d',40),
  1,
  repeat('e',64),
  'annotating',
  3,
  3,
  '{"train":{"pages":1},"validation":{"pages":1},"holdout":{"pages":1}}'::jsonb
);

INSERT INTO private.product_reference_benchmark_pages (
  manifest_id,normalized_url,reference_url,root_domain,partition_name,
  reference_gtin,product_family_key,variant_review_status,
  capture_status,final_url,captured_at,http_status,page_sha256,robots_status,capture_metadata
)
SELECT
  manifest_id,'https://train.example/product-a','https://train.example/product-a',
  'train.example','train','7794626013317','family-train','confirmed',
  'captured','https://train.example/product-a',now(),200,repeat('a',64),'allowed',
  jsonb_build_object(
    'product_page_url_review',jsonb_build_object('classification','confirmed_product_detail'),
    'url_type_review',jsonb_build_object('classification','confirmed_product_detail'),
    'benchmark_capture',jsonb_build_object(
      'ai_train_no',false,'ai_input_no',false,'reference_only_signal',true,
      'content_signals_observed',jsonb_build_array('use=reference')
    )
  )
FROM private.product_reference_benchmark_manifests
WHERE manifest_key='annotation-workflow-test-v1';

INSERT INTO private.product_reference_benchmark_pages (
  manifest_id,normalized_url,reference_url,root_domain,partition_name,
  reference_gtin,product_family_key,variant_review_status,
  capture_status,final_url,captured_at,http_status,page_sha256,robots_status,capture_metadata
)
SELECT
  manifest_id,'https://validation.example/product-b','https://validation.example/product-b',
  'validation.example','validation','7794626013324',NULL,'not_applicable',
  'captured','https://validation.example/product-b',now(),200,repeat('b',64),'allowed',
  jsonb_build_object(
    'product_page_url_review',jsonb_build_object('classification','confirmed_product_detail'),
    'url_type_review',jsonb_build_object('classification','confirmed_product_detail'),
    'benchmark_capture',jsonb_build_object(
      'ai_train_no',false,'ai_input_no',true,'content_signals_observed',jsonb_build_array('ai-input=no')
    )
  )
FROM private.product_reference_benchmark_manifests
WHERE manifest_key='annotation-workflow-test-v1';

INSERT INTO private.product_reference_benchmark_pages (
  manifest_id,normalized_url,reference_url,root_domain,partition_name,
  reference_gtin,product_family_key,variant_review_status,
  capture_status,final_url,captured_at,http_status,page_sha256,robots_status,capture_metadata
)
SELECT
  manifest_id,'https://holdout.example/product-c','https://holdout.example/product-c',
  'holdout.example','holdout','7794626013331','family-holdout','confirmed',
  'captured','https://holdout.example/product-c',now(),200,repeat('c',64),'allowed',
  jsonb_build_object(
    'product_page_url_review',jsonb_build_object('classification','confirmed_product_detail'),
    'url_type_review',jsonb_build_object('classification','confirmed_product_detail'),
    'benchmark_capture',jsonb_build_object(
      'ai_train_no',true,'ai_input_no',false,
      'content_signals_observed',jsonb_build_array('ai-train=no','search=yes','use=reference')
    )
  )
FROM private.product_reference_benchmark_manifests
WHERE manifest_key='annotation-workflow-test-v1';

SET ROLE service_role;

DO $workflow$
DECLARE
  v_train private.product_reference_benchmark_pages%ROWTYPE;
  v_validation private.product_reference_benchmark_pages%ROWTYPE;
  v_holdout private.product_reference_benchmark_pages%ROWTYPE;
  v_fields text[] := ARRAY[
    'name','brand','category','subcategory','price','currency','image',
    'ean_visible_on_page','product_gtin_identity'
  ];
  v_field text;
  v_scope text;
  v_source_url text;
  v_source_hash text;
  v_value jsonb;
  v_annotation_id uuid;
  v_adjudicator_annotation_id uuid;
  v_result jsonb;
  v_labels integer;
  v_eval_labels integer;
BEGIN
  SELECT * INTO v_train FROM private.product_reference_benchmark_pages
  WHERE normalized_url='https://train.example/product-a';
  SELECT * INTO v_validation FROM private.product_reference_benchmark_pages
  WHERE normalized_url='https://validation.example/product-b';
  SELECT * INTO v_holdout FROM private.product_reference_benchmark_pages
  WHERE normalized_url='https://holdout.example/product-c';

  -- AI-input=no blocks any model annotator from using the retailer's page content.
  BEGIN
    PERFORM public.record_product_reference_field_annotation(
      v_validation.page_id,'name','model-forbidden',1::smallint,'present',
      to_jsonb('Blocked model value'::text),to_jsonb('blocked model value'::text),
      'primary_product_page',v_validation.final_url,'Forbidden site evidence',
      'product-title',v_validation.page_sha256,'model','test-model-v1'
    );
    RAISE EXCEPTION 'Expected AI-input=no to block model annotation';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'benchmark_annotation_ai_input_prohibited' THEN RAISE; END IF;
  END;

  -- Train: nine independent field labels; model annotations are permitted only because
  -- the page has no AI-input=no restriction and no extractor output is passed to the RPC.
  FOREACH v_field IN ARRAY v_fields LOOP
    IF v_field='product_gtin_identity' THEN
      v_scope := 'ean_reference_corpus';
      v_source_url := 'https://ean.example/gtin/' || v_train.reference_gtin;
      v_source_hash := NULL;
    ELSE
      v_scope := 'primary_product_page';
      v_source_url := v_train.final_url;
      v_source_hash := v_train.page_sha256;
    END IF;

    v_value := CASE v_field
      WHEN 'name' THEN to_jsonb('Example product A'::text)
      WHEN 'brand' THEN to_jsonb('Example brand'::text)
      WHEN 'category' THEN to_jsonb('Health'::text)
      WHEN 'subcategory' THEN to_jsonb('Personal care'::text)
      WHEN 'price' THEN jsonb_build_object('amount',12.50,'type','regular')
      WHEN 'currency' THEN to_jsonb('USD'::text)
      WHEN 'image' THEN to_jsonb('https://cdn.example/product-a.jpg'::text)
      WHEN 'ean_visible_on_page' THEN 'true'::jsonb
      ELSE to_jsonb(v_train.reference_gtin)
    END;

    v_annotation_id := public.record_product_reference_field_annotation(
      v_train.page_id,v_field,'model-train-1',1::smallint,'present',
      v_value,v_value,v_scope,v_source_url,
      'Independent reference evidence for ' || v_field,
      CASE WHEN v_scope='ean_reference_corpus' THEN 'reference-record/' || v_train.reference_gtin ELSE 'product-main/' || v_field END,
      v_source_hash,'model','test-model-v1'
    );
    v_result := public.finalize_product_reference_field_label(
      v_train.page_id,v_field,1::smallint,NULL,NULL
    );
    IF v_result->>'adjudication_status' <> 'single_review'
       OR v_result->>'evaluation_only' <> 'true' THEN
      RAISE EXCEPTION 'use=reference labels must be single-review and evaluation-only: %',v_result;
    END IF;
  END LOOP;

  -- Validation contains AI-input=no: human annotation is allowed, but evaluation-only.
  FOREACH v_field IN ARRAY v_fields LOOP
    IF v_field='product_gtin_identity' THEN
      v_scope := 'ean_reference_corpus';
      v_source_url := 'https://ean.example/gtin/' || v_validation.reference_gtin;
      v_source_hash := NULL;
    ELSE
      v_scope := 'primary_product_page';
      v_source_url := v_validation.final_url;
      v_source_hash := v_validation.page_sha256;
    END IF;

    v_value := CASE v_field
      WHEN 'name' THEN to_jsonb('Example product B'::text)
      WHEN 'brand' THEN to_jsonb('Example brand B'::text)
      WHEN 'category' THEN to_jsonb('Home'::text)
      WHEN 'subcategory' THEN to_jsonb('Objects'::text)
      WHEN 'price' THEN jsonb_build_object('amount',24.00,'type','regular')
      WHEN 'currency' THEN to_jsonb('USD'::text)
      WHEN 'image' THEN to_jsonb('https://cdn.example/product-b.jpg'::text)
      WHEN 'ean_visible_on_page' THEN 'false'::jsonb
      ELSE to_jsonb(v_validation.reference_gtin)
    END;

    PERFORM public.record_product_reference_field_annotation(
      v_validation.page_id,v_field,'human-validation-1',1::smallint,'present',
      v_value,v_value,v_scope,v_source_url,
      'Human-reviewed reference evidence for ' || v_field,
      CASE WHEN v_scope='ean_reference_corpus' THEN 'reference-record/' || v_validation.reference_gtin ELSE 'product-main/' || v_field END,
      v_source_hash,'human','review-guideline-v1'
    );
    v_result := public.finalize_product_reference_field_label(
      v_validation.page_id,v_field,1::smallint,NULL,NULL
    );
    IF v_result->>'evaluation_only' <> 'true' THEN
      RAISE EXCEPTION 'AI-input=no validation label must be evaluation-only: %',v_result;
    END IF;
  END LOOP;

  -- Holdout requires two distinct annotators; a single annotation must not finalize.
  v_value := to_jsonb('Example product C'::text);
  PERFORM public.record_product_reference_field_annotation(
    v_holdout.page_id,'name','human-holdout-a',1::smallint,'present',
    v_value,v_value,'primary_product_page',v_holdout.final_url,
    'Human A observed the product title','product-title',v_holdout.page_sha256,
    'human','review-guideline-v1'
  );
  -- A model cannot contribute any annotation to a holdout page.
  BEGIN
    PERFORM public.record_product_reference_field_annotation(
      v_holdout.page_id,'name','model-holdout-2',1::smallint,'present',
      v_value,v_value,'primary_product_page',v_holdout.final_url,
      'Model-generated evidence is not an independent human review','product-title',
      v_holdout.page_sha256,'model','test-model-v1'
    );
    RAISE EXCEPTION 'Expected holdout annotation RPC to reject a model annotator';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'benchmark_holdout_requires_human_annotator' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.finalize_product_reference_field_label(
      v_holdout.page_id,'name',1::smallint,NULL,NULL
    );
    RAISE EXCEPTION 'Expected holdout gate to reject fewer than two human annotators';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'benchmark_holdout_requires_two_human_annotators' THEN RAISE; END IF;
  END;
  PERFORM public.record_product_reference_field_annotation(
    v_holdout.page_id,'name','human-holdout-b',1::smallint,'present',
    v_value,v_value,'primary_product_page',v_holdout.final_url,
    'Human B independently observed the product title','product-title',v_holdout.page_sha256,
    'human','review-guideline-v1'
  );
  v_result := public.finalize_product_reference_field_label(
    v_holdout.page_id,'name',1::smallint,NULL,NULL
  );
  IF v_result->>'adjudication_status' <> 'dual_agreement'
     OR v_result->>'evaluation_only' <> 'true' THEN
    RAISE EXCEPTION 'Holdout name should be dual-agreement/evaluation-only: %',v_result;
  END IF;

  -- Conflicting independent reviews require a third, separate human adjudicator.
  PERFORM public.record_product_reference_field_annotation(
    v_holdout.page_id,'brand','human-holdout-a',1::smallint,'present',
    to_jsonb('Brand A'::text),to_jsonb('brand-a'::text),
    'primary_product_page',v_holdout.final_url,'Human A brand evidence',
    'brand-label',v_holdout.page_sha256,'human','review-guideline-v1'
  );
  PERFORM public.record_product_reference_field_annotation(
    v_holdout.page_id,'brand','human-holdout-b',1::smallint,'present',
    to_jsonb('Brand B'::text),to_jsonb('brand-b'::text),
    'primary_product_page',v_holdout.final_url,'Human B brand evidence',
    'brand-label',v_holdout.page_sha256,'human','review-guideline-v1'
  );
  BEGIN
    PERFORM public.finalize_product_reference_field_label(
      v_holdout.page_id,'brand',1::smallint,NULL,NULL
    );
    RAISE EXCEPTION 'Expected conflicting holdout annotations to require adjudication';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'benchmark_annotation_conflict_requires_adjudicator' THEN RAISE; END IF;
  END;
  v_adjudicator_annotation_id := public.record_product_reference_field_annotation(
    v_holdout.page_id,'brand','human-adjudicator',2::smallint,'present',
    to_jsonb('Brand A'::text),to_jsonb('brand-a'::text),
    'primary_product_page',v_holdout.final_url,
    'Adjudicator independently confirmed the brand text',
    'brand-label',v_holdout.page_sha256,'human','review-guideline-v1'
  );
  v_result := public.finalize_product_reference_field_label(
    v_holdout.page_id,'brand',1::smallint,'human-adjudicator',v_adjudicator_annotation_id
  );
  IF v_result->>'adjudication_status' <> 'adjudicated'
     OR v_result->>'annotation_count' <> '3'
     OR v_result->>'evaluation_only' <> 'true' THEN
    RAISE EXCEPTION 'Holdout conflict was not adjudicated correctly: %',v_result;
  END IF;

  -- Remaining holdout fields need two independent, matching annotations.
  FOREACH v_field IN ARRAY ARRAY[
    'category','subcategory','price','currency','image',
    'ean_visible_on_page','product_gtin_identity'
  ] LOOP
    IF v_field='product_gtin_identity' THEN
      v_scope := 'ean_reference_corpus';
      v_source_url := 'https://ean.example/gtin/' || v_holdout.reference_gtin;
      v_source_hash := NULL;
    ELSE
      v_scope := 'primary_product_page';
      v_source_url := v_holdout.final_url;
      v_source_hash := v_holdout.page_sha256;
    END IF;

    v_value := CASE v_field
      WHEN 'category' THEN to_jsonb('Beauty'::text)
      WHEN 'subcategory' THEN to_jsonb('Nail polish'::text)
      WHEN 'price' THEN jsonb_build_object('amount',8.75,'type','regular')
      WHEN 'currency' THEN to_jsonb('ARS'::text)
      WHEN 'image' THEN to_jsonb('https://cdn.example/product-c.jpg'::text)
      WHEN 'ean_visible_on_page' THEN 'true'::jsonb
      ELSE to_jsonb(v_holdout.reference_gtin)
    END;

    PERFORM public.record_product_reference_field_annotation(
      v_holdout.page_id,v_field,'human-holdout-a',1::smallint,'present',
      v_value,v_value,v_scope,v_source_url,
      'Human A evidence for ' || v_field,
      CASE WHEN v_scope='ean_reference_corpus' THEN 'reference-record/' || v_holdout.reference_gtin ELSE 'product-main/' || v_field END,
      v_source_hash,'human','review-guideline-v1'
    );
    PERFORM public.record_product_reference_field_annotation(
      v_holdout.page_id,v_field,'human-holdout-b',1::smallint,'present',
      v_value,v_value,v_scope,v_source_url,
      'Human B independent evidence for ' || v_field,
      CASE WHEN v_scope='ean_reference_corpus' THEN 'reference-record/' || v_holdout.reference_gtin ELSE 'product-main/' || v_field END,
      v_source_hash,'human','review-guideline-v1'
    );
    v_result := public.finalize_product_reference_field_label(
      v_holdout.page_id,v_field,1::smallint,NULL,NULL
    );
    IF v_result->>'adjudication_status' <> 'dual_agreement'
       OR v_result->>'evaluation_only' <> 'true' THEN
      RAISE EXCEPTION 'Holdout field should be dual-agreement/evaluation-only: %',v_result;
    END IF;
  END LOOP;

  -- EAN visibility is a page-level boolean; GTIN identity is an independent sourced string.
  IF NOT EXISTS (
    SELECT 1 FROM private.product_reference_field_labels
    WHERE page_id=v_holdout.page_id AND field_name='ean_visible_on_page'
      AND availability_status='present' AND reference_value='true'::jsonb
      AND source_scope='primary_product_page'
  ) OR NOT EXISTS (
    SELECT 1 FROM private.product_reference_field_labels
    WHERE page_id=v_holdout.page_id AND field_name='product_gtin_identity'
      AND availability_status='present'
      AND reference_value=to_jsonb(v_holdout.reference_gtin)
      AND source_scope='ean_reference_corpus'
  ) THEN
    RAISE EXCEPTION 'EAN visibility and GTIN identity were not kept independent';
  END IF;

  SELECT count(*)::integer INTO v_labels
  FROM private.product_reference_field_labels l
  JOIN private.product_reference_benchmark_pages p ON p.page_id=l.page_id
  WHERE p.manifest_id=v_train.manifest_id;

  SELECT count(*)::integer INTO v_eval_labels
  FROM private.product_reference_field_labels l
  JOIN private.product_reference_benchmark_pages p ON p.page_id=l.page_id
  WHERE p.manifest_id=v_train.manifest_id AND l.evaluation_only;

  IF v_labels<>27 OR v_eval_labels<>27 THEN
    RAISE EXCEPTION 'Unexpected label/evaluation-only counts: labels %, evaluation-only %',v_labels,v_eval_labels;
  END IF;

  v_result := public.freeze_product_reference_benchmark_manifest(
    v_train.manifest_id,'benchmark-test-adjudicator'
  );
  IF v_result->>'status'<>'frozen'
     OR v_result->>'page_count'<>'3'
     OR v_result->>'domain_count'<>'3'
     OR v_result->>'field_label_count'<>'27' THEN
    RAISE EXCEPTION 'Completed benchmark did not freeze correctly: %',v_result;
  END IF;

  -- Frozen manifests cannot accept new annotations.
  BEGIN
    PERFORM public.record_product_reference_field_annotation(
      v_train.page_id,'name','late-annotator',2::smallint,'present',
      to_jsonb('Late name'::text),to_jsonb('late name'::text),
      'primary_product_page',v_train.final_url,'Late evidence',
      'product-title',v_train.page_sha256,'human','review-guideline-v1'
    );
    RAISE EXCEPTION 'Expected frozen manifest to reject new annotations';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'benchmark_annotation_manifest_closed' THEN RAISE; END IF;
  END;

  IF (SELECT status FROM private.product_reference_benchmark_manifests
      WHERE manifest_id=v_train.manifest_id) <> 'frozen' THEN
    RAISE EXCEPTION 'Manifest status was not persisted as frozen';
  END IF;
END;
$workflow$;

RESET ROLE;

SELECT 'independent product reference annotation workflow passed' AS result;
