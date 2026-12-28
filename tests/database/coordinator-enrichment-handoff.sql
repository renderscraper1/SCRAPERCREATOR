DO $owner_aware_coordinator_enrichment_test$
DECLARE
  v_shard text := 'worker-owner-enrichment-test';
  v_domain text := 'owner-enrichment-handoff.test';
  v_url text := 'https://owner-enrichment-handoff.test/products/item-1';
  v_queue_id uuid := gen_random_uuid();
  v_payload jsonb;
  v_result jsonb;
  v_event public.scraper_cluster_outbox%ROWTYPE;
  v_handoff public.scraper_cluster_enrichment_handoffs%ROWTYPE;
  v_digest text;
  v_count integer;
BEGIN
  UPDATE public.scraper_cluster_config
  SET canary_enabled=true,canary_domains=ARRAY[v_domain]
  WHERE singleton;

  INSERT INTO public.scraper_cluster_shards(
    shard_id,project_ref,project_url,region,status,schema_version,worker_version,
    capacity_weight,token_hash,capabilities,last_health,registered_at,updated_at
  ) VALUES (
    v_shard,'eeeeeeeeeeeeeeeeeeee','https://eeeeeeeeeeeeeeeeeeee.supabase.co',
    'sa-east-1','healthy',1,'worker-owner-enrichment-test-v1',1,repeat('e',64),
    '{"product_extractor":true,"autonomous_processing":true}'::jsonb,
    '{"runtime_status":"healthy"}'::jsonb,now(),now()
  )
  ON CONFLICT (shard_id) DO UPDATE SET
    status='healthy',schema_version=1,token_hash=EXCLUDED.token_hash,updated_at=now();

  INSERT INTO public.scraper_cluster_domain_routes(domain,shard_id,status)
  VALUES (v_domain,v_shard,'active')
  ON CONFLICT (domain) DO UPDATE SET shard_id=EXCLUDED.shard_id,status='active',updated_at=now();

  INSERT INTO public.product_extractions(
    url,domain,name,brand,category,subcategory,ean,ean_verified,
    status,confidence,evidence,ai_used,ai_input_tokens,ai_output_tokens
  ) VALUES (
    v_url,v_domain,'One Product',NULL,NULL,NULL,NULL,false,
    'partial',0.5,'{}'::jsonb,false,0,0
  );

  v_payload := jsonb_build_object(
    'schema_version',1,
    'source_queue_id',v_queue_id,
    'source_queue_attempt',1,
    'url',v_url,
    'domain',v_domain,
    'ai_input_allowed',true,
    'missing_fields',jsonb_build_array('brand','category','unsupported_field'),
    'page_excerpt','One Product Description Brand Apple Category Electronics',
    'idempotency_key','product-enrichment-request:'||v_shard||':'||v_queue_id::text
  );

  v_result := public.accept_scraper_cluster_enrichment_handoff(v_shard,v_payload);
  IF v_result->>'accepted' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'false'
     OR v_result->'central_missing_fields' <> jsonb_build_array('brand','category') THEN
    RAISE EXCEPTION 'coordinator did not accept owner-scoped request with only true missing fields: %',v_result;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.product_enrichment_queue
    WHERE url=v_url AND status='pending' AND ai_input_allowed=true
      AND missing_fields=jsonb_build_array('brand','category')
  ) THEN
    RAISE EXCEPTION 'central Gemini queue row was not created from bounded worker evidence';
  END IF;

  -- A policy change between request and retry is not an identity conflict.
  -- Permission can be downgraded while awaiting work, but never upgraded again.
  v_payload := jsonb_set(v_payload,'{ai_input_allowed}','false'::jsonb);
  v_result := public.accept_scraper_cluster_enrichment_handoff(v_shard,v_payload);
  IF v_result->>'accepted' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'policy downgrade retry caused an idempotency conflict: %',v_result;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.product_enrichment_queue
    WHERE url=v_url AND status='pending' AND ai_input_allowed=false
  ) THEN
    RAISE EXCEPTION 'robots policy downgrade was not propagated to central queue';
  END IF;

  v_payload := jsonb_set(v_payload,'{ai_input_allowed}','true'::jsonb);
  v_result := public.accept_scraper_cluster_enrichment_handoff(v_shard,v_payload);
  IF v_result->>'accepted' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'true'
     OR NOT EXISTS (
       SELECT 1 FROM public.product_enrichment_queue
       WHERE url=v_url AND ai_input_allowed=false
     ) THEN
    RAISE EXCEPTION 'robots AI-input permission was incorrectly upgraded on retry';
  END IF;

  -- Simulate the coordinator's deterministic-only processing for a denied job.
  -- The queue-status trigger must emit one versioned owner result.
  UPDATE public.product_extractions
  SET brand='Apple',category='Electronics',
      evidence=jsonb_build_object(
        'brand',jsonb_build_object('method','visible_text_labelled_brand'),
        'category',jsonb_build_object('method','html_breadcrumbs')
      ),
      ai_used=false,ai_model=NULL,
      ai_input_tokens=0,ai_output_tokens=0,
      updated_at=now()
  WHERE url=v_url;
  UPDATE public.product_enrichment_queue
  SET status='completed',missing_fields='[]'::jsonb,
      locked_at=NULL,last_error=NULL,updated_at=now()
  WHERE url=v_url;

  SELECT * INTO v_handoff
  FROM public.scraper_cluster_enrichment_handoffs
  WHERE source_shard_id=v_shard AND source_queue_id=v_queue_id;
  IF v_handoff.status IS DISTINCT FROM 'result_queued'
     OR v_handoff.result_event_id IS NULL OR v_handoff.result_sha256 IS NULL THEN
    RAISE EXCEPTION 'central terminal queue event did not produce a durable owner result: %',to_jsonb(v_handoff);
  END IF;

  SELECT * INTO v_event
  FROM public.scraper_cluster_outbox
  WHERE event_id=v_handoff.result_event_id;
  IF NOT FOUND OR v_event.event_type IS DISTINCT FROM 'product.enrichment.apply'
     OR v_event.target_shard_id IS DISTINCT FROM v_shard
     OR v_event.payload->>'source_queue_id' IS DISTINCT FROM v_queue_id::text
     OR v_event.payload->>'ai_input_allowed' IS DISTINCT FROM 'false'
     OR v_event.payload->>'result_sha256' IS DISTINCT FROM v_handoff.result_sha256 THEN
    RAISE EXCEPTION 'owner result outbox envelope is invalid: %',to_jsonb(v_event);
  END IF;
  v_digest := encode(extensions.digest(convert_to(
    jsonb_set(v_event.payload-'result_sha256','{confidence}',
      to_jsonb((v_event.payload->>'confidence')::numeric(5,4)),true)::text,
    'UTF8'),'sha256'),'hex');
  IF v_digest IS DISTINCT FROM v_event.payload->>'result_sha256' THEN
    RAISE EXCEPTION 'owner result payload digest did not validate';
  END IF;

  -- Duplicate request must not create a second central queue row or result event.
  v_result := public.accept_scraper_cluster_enrichment_handoff(v_shard,v_payload);
  IF v_result->>'accepted' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'duplicate worker request was not idempotently accepted: %',v_result;
  END IF;
  SELECT count(*) INTO v_count FROM public.scraper_cluster_outbox
  WHERE idempotency_key='product-enrichment-result:'||v_shard||':'||v_queue_id::text;
  IF v_count<>1 THEN RAISE EXCEPTION 'duplicate worker request created duplicate result event'; END IF;

  v_result := public.ack_scraper_cluster_enrichment_handoff(v_shard,v_queue_id,v_handoff.result_sha256);
  IF v_result->>'acknowledged' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'owner acknowledgement did not complete handoff: %',v_result;
  END IF;
  v_result := public.ack_scraper_cluster_enrichment_handoff(v_shard,v_queue_id,v_handoff.result_sha256);
  IF v_result->>'acknowledged' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'owner acknowledgement replay was not idempotent: %',v_result;
  END IF;

  BEGIN
    PERFORM public.accept_scraper_cluster_enrichment_handoff(
      'different-worker',
      jsonb_set(jsonb_set(v_payload,'{source_queue_id}',to_jsonb(gen_random_uuid()::text)),
        '{idempotency_key}',to_jsonb('product-enrichment-request:different-worker:'||gen_random_uuid()::text))
    );
    RAISE EXCEPTION 'wrong owner handoff unexpectedly accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM='wrong owner handoff unexpectedly accepted' THEN RAISE; END IF;
  END;
END;
$owner_aware_coordinator_enrichment_test$;

SELECT 'coordinator owner-aware enrichment acceptance, central queue trigger, result outbox, owner acknowledgement and replay tests passed' AS result;
