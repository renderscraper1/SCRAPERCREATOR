BEGIN;

DO $owner_aware_enrichment_result_test$
DECLARE
  v_shard text := 'worker-owner-enrichment-test';
  v_url text := 'https://owner-enrichment-handoff.test/products/item-1';
  v_queue_id uuid := gen_random_uuid();
  v_payload jsonb;
  v_result jsonb;
  v_product public.product_extractions%ROWTYPE;
  v_queue public.product_enrichment_queue%ROWTYPE;
  v_digest text;
BEGIN
  UPDATE private.scraper_worker_runtime
  SET shard_id=v_shard,status='standby',enrichment_handoff_enabled=false
  WHERE singleton;
  IF NOT FOUND THEN RAISE EXCEPTION 'worker_runtime_singleton_missing'; END IF;

  INSERT INTO public.product_extractions(
    url,domain,platform,name,brand,category,subcategory,ean,ean_verified,
    status,confidence,evidence,ai_used,ai_input_tokens,ai_output_tokens
  ) VALUES (
    v_url,'owner-enrichment-handoff.test','test-platform',
    'Product One','LocalBrand',NULL,NULL,NULL,false,
    'partial',0.5,'{}'::jsonb,false,0,0
  );

  INSERT INTO public.product_enrichment_queue(
    id,url,domain,page_excerpt,missing_fields,status,attempts,max_attempts,next_attempt_at
  ) VALUES (
    v_queue_id,v_url,'owner-enrichment-handoff.test','worker cached source excerpt',
    '["category","subcategory"]'::jsonb,'handoff_pending',1,8,now()
  );

  v_payload := jsonb_build_object(
    'schema_version',1,
    'source_shard_id',v_shard,
    'source_queue_id',v_queue_id,
    'source_queue_attempt',1,
    'ai_input_allowed',false,
    'url',v_url,
    'domain','owner-enrichment-handoff.test',
    'idempotency_key','product-enrichment-result:'||v_shard||':'||v_queue_id::text,
    'result_status','completed',
    'requested_fields',jsonb_build_array('category','subcategory'),
    'fields',jsonb_build_object(
      'ean',NULL,'name','Central Name','brand','Must Not Replace LocalBrand',
      'category','Computers','subcategory','Gaming'
    ),
    'field_evidence',jsonb_build_object(
      'name',jsonb_build_object('method','central_test','confidence',0.9),
      'brand',jsonb_build_object('method','central_test','confidence',0.9),
      'category',jsonb_build_object('method','central_test','confidence',0.9),
      'subcategory',jsonb_build_object('method','central_test','confidence',0.9)
    ),
    'remaining_fields',jsonb_build_array('ean'),
    'ean_verified',false,
    'confidence',0.9800::numeric(5,4),
    'ai_used',true,
    'ai_model','gemini-test-model',
    'ai_input_tokens',128,
    'ai_output_tokens',24,
    'last_error',NULL,
    'source_updated_at',now()
  );
  -- Simulate the JSON/JavaScript transport which trims numeric display scale.
  v_payload := jsonb_set(v_payload,'{confidence}',
    to_jsonb(trim_scale((v_payload->>'confidence')::numeric)),true);
  IF v_payload->>'confidence' IS DISTINCT FROM '0.98' THEN
    RAISE EXCEPTION 'numeric confidence transport fixture did not trim scale';
  END IF;
  -- Worker digest validation restores the source numeric(5,4) contract.
  v_digest := encode(extensions.digest(convert_to(
    jsonb_set(v_payload,'{confidence}',
      to_jsonb((v_payload->>'confidence')::numeric(5,4)),true)::text,
    'UTF8'),'sha256'),'hex');
  v_payload := v_payload || jsonb_build_object('result_sha256',v_digest);

  v_result := public.apply_scraper_cluster_enrichment_result(v_payload);
  IF v_result->>'applied' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'false'
     OR (v_result->>'fields_written')::integer <> 2 THEN
    RAISE EXCEPTION 'owner enrichment result was not applied correctly: %',v_result;
  END IF;

  SELECT * INTO v_product FROM public.product_extractions WHERE url=v_url;
  IF v_product.brand IS DISTINCT FROM 'LocalBrand'
     OR v_product.category IS DISTINCT FROM 'Computers'
     OR v_product.subcategory IS DISTINCT FROM 'Gaming'
     OR v_product.name IS DISTINCT FROM 'Product One'
     OR v_product.ean IS NOT NULL
     OR v_product.ai_used IS DISTINCT FROM true
     OR v_product.ai_input_tokens < 128 THEN
    RAISE EXCEPTION 'worker product ownership/conditional field update failed: %',to_jsonb(v_product);
  END IF;
  IF v_product.evidence->'brand' IS NOT NULL THEN
    RAISE EXCEPTION 'central brand evidence replaced locally owned brand evidence';
  END IF;
  IF v_product.evidence->'category'->>'method' IS DISTINCT FROM 'central_test' THEN
    RAISE EXCEPTION 'field-level central evidence was not merged';
  END IF;

  SELECT * INTO v_queue FROM public.product_enrichment_queue WHERE id=v_queue_id;
  IF v_queue.status IS DISTINCT FROM 'completed'
     OR v_queue.missing_fields IS DISTINCT FROM '["ean"]'::jsonb
     OR v_queue.page_excerpt IS DISTINCT FROM 'worker cached source excerpt' THEN
    RAISE EXCEPTION 'worker-local queue was not reconciled: %',to_jsonb(v_queue);
  END IF;

  v_result := public.apply_scraper_cluster_enrichment_result(v_payload);
  IF v_result->>'applied' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'duplicate enrichment result was not idempotent: %',v_result;
  END IF;

  -- A payload changed under the same idempotency key must be rejected.
  BEGIN
    v_payload := jsonb_set(v_payload,'{fields,category}','"Conflicting Category"'::jsonb);
    v_payload := v_payload - 'result_sha256';
    v_digest := encode(extensions.digest(convert_to(v_payload::text,'UTF8'),'sha256'),'hex');
    v_payload := v_payload || jsonb_build_object('result_sha256',v_digest);
    PERFORM public.apply_scraper_cluster_enrichment_result(v_payload);
    RAISE EXCEPTION 'conflicting replay was not rejected';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM='conflicting replay was not rejected' THEN RAISE; END IF;
  END;
END;
$owner_aware_enrichment_result_test$;

ROLLBACK;
SELECT 'worker owner-aware enrichment application, null-only writes, evidence preservation and idempotent replay passed' AS result;
