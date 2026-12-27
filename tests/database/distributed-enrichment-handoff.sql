BEGIN;

DO $distributed_enrichment_handoff_test$
DECLARE
  v_shard text := 'worker-enrichment-handoff-test';
  v_domain text := 'distributed-enrichment-handoff.test';
  v_url text := 'https://distributed-enrichment-handoff.test/products/partial-item';
  v_queue_id uuid;
  v_event_id uuid := gen_random_uuid();
  v_payload jsonb;
  v_result jsonb;
  v_claim public.scraper_cluster_inbox%ROWTYPE;
  v_enrichment public.product_enrichment_queue%ROWTYPE;
  v_no_excerpt_url text := 'https://distributed-enrichment-handoff.test/products/no-excerpt';
  v_no_excerpt_queue_id uuid;
  v_no_excerpt_event_id uuid := gen_random_uuid();
  v_denied_url text := 'https://distributed-enrichment-handoff.test/products/robots-ai-denied';
  v_denied_queue_id uuid;
  v_denied_event_id uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.scraper_cluster_shards(
    shard_id,project_ref,project_url,region,status,schema_version,worker_version,
    capacity_weight,token_hash,capabilities,last_health,registered_at,updated_at
  ) VALUES (
    v_shard,'eeeeeeeeeeeeeeeeeeee','https://eeeeeeeeeeeeeeeeeeee.supabase.co',
    'sa-east-1','healthy',1,'worker-enrichment-handoff-test-v1',1,
    repeat('e',64),
    '{"product_extractor":true,"autonomous_processing":true}'::jsonb,
    '{"heartbeat_only":false,"runtime_status":"ready"}'::jsonb,
    now(),now()
  )
  ON CONFLICT (shard_id) DO UPDATE SET
    status='healthy',schema_version=1,worker_version='worker-enrichment-handoff-test-v1',
    token_hash=EXCLUDED.token_hash,updated_at=now();

  INSERT INTO public.scraper_cluster_domain_routes(
    domain,shard_id,route_epoch,routing_algorithm,assignment_reason,status,assigned_at,updated_at
  ) VALUES (
    v_domain,v_shard,1,'test','first_assignment','active',now(),now()
  )
  ON CONFLICT (domain) DO UPDATE SET
    shard_id=EXCLUDED.shard_id,route_epoch=EXCLUDED.route_epoch,status='active',updated_at=now();

  INSERT INTO public.product_extraction_queue(
    url,status,attempts,max_attempts,next_attempt_at
  ) VALUES (v_url,'pending',0,3,now())
  RETURNING id INTO v_queue_id;

  v_payload := jsonb_build_object(
    'schema_version',1,
    'idempotency_key','product-extraction:'||v_queue_id::text||':1',
    'task_id',v_queue_id,
    'task_attempt',1,
    'url',v_url,
    'extraction',jsonb_build_object(
      'status','partial',
      'confidence',0.98,
      'platform','woocommerce',
      'ean',NULL,
      'name','Distributed Test Processor',
      'brand',NULL,
      'category','Processors',
      'subcategory',NULL,
      'image_url','https://distributed-enrichment-handoff.test/image.webp',
      'price',1234.50,
      'currency','ARS',
      'evidence',jsonb_build_object(
        'name',jsonb_build_object('method','json_ld','confidence',0.98),
        '_content_policy',jsonb_build_object('ai_input_allowed',true,'ai_train_allowed',true)
      ),
      'ai_used',false,
      'ai_input_tokens',0,
      'ai_output_tokens',0,
      'fetched_at',now()
    ),
    'enrichment',jsonb_build_object(
      'missing_fields',jsonb_build_array('brand','subcategory','name','unsupported_field'),
      'page_excerpt',repeat('verified product page text ',400)
    )
  );

  v_result := public.accept_scraper_cluster_inbox_event(
    v_event_id,v_shard,'product.extraction.completed',v_domain,v_payload
  );
  IF v_result->>'status' IS DISTINCT FROM 'accepted' THEN
    RAISE EXCEPTION 'partial distributed result was not accepted: %',v_result;
  END IF;

  SELECT * INTO v_claim
  FROM public.claim_scraper_cluster_inbox_events(10,60)
  WHERE event_id=v_event_id;
  IF NOT FOUND OR v_claim.materialization_lease_token IS NULL THEN
    RAISE EXCEPTION 'partial distributed result was not claimed';
  END IF;

  v_result := public.materialize_scraper_cluster_inbox_event(
    v_event_id,v_claim.materialization_lease_token
  );
  IF v_result->>'materialized' IS DISTINCT FROM 'true'
     OR v_result->'outcome'->>'enrichment_queued' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'partial distributed result was not routed to central enrichment: %',v_result;
  END IF;

  SELECT * INTO v_enrichment
  FROM public.product_enrichment_queue
  WHERE url=v_url;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'coordinator enrichment queue row was not created';
  END IF;
  IF v_enrichment.status <> 'pending'
     OR v_enrichment.domain <> v_domain
     OR v_enrichment.page_excerpt <> left(v_payload->'enrichment'->>'page_excerpt',7000)
     OR v_enrichment.missing_fields <> jsonb_build_array('brand','subcategory')
     OR v_enrichment.ai_input_allowed IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'coordinator enrichment queue content is incorrect: %',to_jsonb(v_enrichment);
  END IF;
  IF v_result->'outcome'->'enrichment_missing_fields' <> jsonb_build_array('brand','subcategory') THEN
    RAISE EXCEPTION 'materializer did not report only truly missing supported fields: %',v_result;
  END IF;
  IF (SELECT status FROM public.product_extractions WHERE url=v_url) <> 'partial' THEN
    RAISE EXCEPTION 'raw distributed extraction status was not preserved';
  END IF;
  IF (SELECT ean_verified FROM public.product_extractions WHERE url=v_url) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'worker GTIN checksum must not become central identity verification';
  END IF;

  -- Empty page evidence must not create an AI job, even when fields are missing.
  INSERT INTO public.product_extraction_queue(
    url,status,attempts,max_attempts,next_attempt_at
  ) VALUES (v_no_excerpt_url,'pending',0,3,now())
  RETURNING id INTO v_no_excerpt_queue_id;

  v_payload := jsonb_build_object(
    'schema_version',1,
    'idempotency_key','product-extraction:'||v_no_excerpt_queue_id::text||':1',
    'task_id',v_no_excerpt_queue_id,
    'task_attempt',1,
    'url',v_no_excerpt_url,
    'extraction',jsonb_build_object(
      'status','partial','confidence',0.8,'platform','woocommerce',
      'ean',NULL,'name','No Excerpt Product','brand',NULL,'category',NULL,'subcategory',NULL,
      'image_url',NULL,'price',NULL,'currency',NULL,'evidence','{}'::jsonb,
      'ai_used',false,'ai_input_tokens',0,'ai_output_tokens',0,'fetched_at',now()
    ),
    'enrichment',jsonb_build_object(
      'missing_fields',jsonb_build_array('brand'),
      'page_excerpt',''
    )
  );
  PERFORM public.accept_scraper_cluster_inbox_event(
    v_no_excerpt_event_id,v_shard,'product.extraction.completed',v_domain,v_payload
  );
  SELECT * INTO v_claim
  FROM public.claim_scraper_cluster_inbox_events(10,60)
  WHERE event_id=v_no_excerpt_event_id;
  v_result := public.materialize_scraper_cluster_inbox_event(
    v_no_excerpt_event_id,v_claim.materialization_lease_token
  );
  IF v_result->'outcome'->>'enrichment_queued' IS DISTINCT FROM 'false'
     OR EXISTS (SELECT 1 FROM public.product_enrichment_queue WHERE url=v_no_excerpt_url) THEN
    RAISE EXCEPTION 'empty page excerpt unexpectedly created central enrichment work';
  END IF;
  -- Missing policy provenance must create a deterministic-only queue row.
  INSERT INTO public.product_extraction_queue(
    url,status,attempts,max_attempts,next_attempt_at
  ) VALUES (v_denied_url,'pending',0,3,now())
  RETURNING id INTO v_denied_queue_id;

  v_payload := jsonb_build_object(
    'schema_version',1,
    'idempotency_key','product-extraction:'||v_denied_queue_id::text||':1',
    'task_id',v_denied_queue_id,
    'task_attempt',1,
    'url',v_denied_url,
    'extraction',jsonb_build_object(
      'status','partial','confidence',0.8,'platform','woocommerce',
      'ean',NULL,'name','Robots Denied Product','brand',NULL,'category',NULL,'subcategory',NULL,
      'image_url',NULL,'price',NULL,'currency',NULL,'evidence','{}'::jsonb,
      'ai_used',false,'ai_input_tokens',0,'ai_output_tokens',0,'fetched_at',now()
    ),
    'enrichment',jsonb_build_object(
      'missing_fields',jsonb_build_array('brand'),
      'page_excerpt','Explicit visible product description and Marca label'
    )
  );
  PERFORM public.accept_scraper_cluster_inbox_event(
    v_denied_event_id,v_shard,'product.extraction.completed',v_domain,v_payload
  );
  SELECT * INTO v_claim
  FROM public.claim_scraper_cluster_inbox_events(10,60)
  WHERE event_id=v_denied_event_id;
  v_result := public.materialize_scraper_cluster_inbox_event(
    v_denied_event_id,v_claim.materialization_lease_token
  );
  SELECT * INTO v_enrichment
  FROM public.product_enrichment_queue
  WHERE url=v_denied_url;
  IF NOT FOUND OR v_enrichment.ai_input_allowed IS DISTINCT FROM false
     OR v_enrichment.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'missing AI-input policy provenance did not fail closed: %',to_jsonb(v_enrichment);
  END IF;

  -- Empty page evidence must not create an AI job, even when fields are missing.
  INSERT INTO public.product_extraction_queue(
    url,status,attempts,max_attempts,next_attempt_at
  ) VALUES (v_no_excerpt_url,'pending',0,3,now())
  RETURNING id INTO v_no_excerpt_queue_id;

  v_payload := jsonb_build_object(
    'schema_version',1,
    'idempotency_key','product-extraction:'||v_no_excerpt_queue_id::text||':1',
    'task_id',v_no_excerpt_queue_id,
    'task_attempt',1,
    'url',v_no_excerpt_url,
    'extraction',jsonb_build_object(
      'status','partial','confidence',0.8,'platform','woocommerce',
      'ean',NULL,'name','No Excerpt Product','brand',NULL,'category',NULL,'subcategory',NULL,
      'image_url',NULL,'price',NULL,'currency',NULL,'evidence','{}'::jsonb,
      'ai_used',false,'ai_input_tokens',0,'ai_output_tokens',0,'fetched_at',now()
    ),
    'enrichment',jsonb_build_object(
      'missing_fields',jsonb_build_array('brand'),
      'page_excerpt',''
    )
  );
  PERFORM public.accept_scraper_cluster_inbox_event(
    v_no_excerpt_event_id,v_shard,'product.extraction.completed',v_domain,v_payload
  );
  SELECT * INTO v_claim
  FROM public.claim_scraper_cluster_inbox_events(10,60)
  WHERE event_id=v_no_excerpt_event_id;
  v_result := public.materialize_scraper_cluster_inbox_event(
    v_no_excerpt_event_id,v_claim.materialization_lease_token
  );
  IF v_result->'outcome'->>'enrichment_queued' IS DISTINCT FROM 'false'
     OR EXISTS (SELECT 1 FROM public.product_enrichment_queue WHERE url=v_no_excerpt_url) THEN
    RAISE EXCEPTION 'empty page excerpt unexpectedly created central enrichment work';
  END IF;
END;
$distributed_enrichment_handoff_test$;

ROLLBACK;

SELECT 'distributed partial extraction evidence reaches the central enrichment queue; unsupported and present fields are filtered; empty excerpts are not queued' AS result;
