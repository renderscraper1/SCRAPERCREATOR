BEGIN;

DO $materializer_test$
DECLARE
  v_shard text := 'worker-materializer-test';
  v_domain text := 'result-materializer.test';
  v_url text := 'https://result-materializer.test/products/test-item';
  v_queue_id uuid;
  v_event_id uuid := gen_random_uuid();
  v_failure_queue_id uuid;
  v_failure_event_id uuid := gen_random_uuid();
  v_terminal_queue_id uuid;
  v_terminal_event_id uuid := gen_random_uuid();
  v_payload jsonb;
  v_result jsonb;
  v_claim public.scraper_cluster_inbox%ROWTYPE;
  v_duplicate jsonb;
  v_conflict jsonb;
  v_unsupported_count integer;
BEGIN
  INSERT INTO public.scraper_cluster_shards(
    shard_id,project_ref,project_url,region,status,schema_version,worker_version,
    capacity_weight,token_hash,capabilities,last_health,registered_at,updated_at
  ) VALUES (
    v_shard,'aaaaaaaaaaaaaaaaaaaa','https://aaaaaaaaaaaaaaaaaaaa.supabase.co',
    'sa-east-1','healthy',1,'worker-materializer-test-v1',1,
    repeat('a',64),
    '{"product_extractor":true,"autonomous_processing":false}'::jsonb,
    '{"heartbeat_only":true,"runtime_status":"standby"}'::jsonb,
    now(),now()
  )
  ON CONFLICT (shard_id) DO UPDATE SET
    status='healthy',schema_version=1,worker_version='worker-materializer-test-v1',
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
      'status','complete',
      'confidence',0.99,
      'platform','woocommerce',
      'ean','7790001000008',
      'ean_checksum_valid',true,
      'name','Test result product',
      'brand','Test brand',
      'category','Test category',
      'subcategory','Test subcategory',
      'image_url','https://result-materializer.test/image.webp',
      'price',1234.50,
      'currency','ARS',
      'evidence',jsonb_build_object('test_fixture',true),
      'ai_used',false,
      'ai_input_tokens',0,
      'ai_output_tokens',0,
      'fetched_at',now()
    )
  );

  v_result := public.accept_scraper_cluster_inbox_event(
    v_event_id,v_shard,'product.extraction.completed',v_domain,v_payload
  );
  IF v_result->>'status' IS DISTINCT FROM 'accepted' THEN
    RAISE EXCEPTION 'first extraction event was not accepted: %',v_result;
  END IF;

  SELECT * INTO v_claim
  FROM public.claim_scraper_cluster_inbox_events(10,60)
  WHERE event_id=v_event_id;
  IF NOT FOUND OR v_claim.materialization_lease_token IS NULL THEN
    RAISE EXCEPTION 'extraction event was not claimed';
  END IF;

  v_result := public.materialize_scraper_cluster_inbox_event(
    v_event_id,v_claim.materialization_lease_token
  );
  IF v_result->>'materialized' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'extraction event was not materialized: %',v_result;
  END IF;

  IF (SELECT count(*) FROM public.product_extractions WHERE url=v_url) <> 1 THEN
    RAISE EXCEPTION 'product extraction result was not inserted exactly once';
  END IF;
  IF (SELECT ean_verified FROM public.product_extractions WHERE url=v_url) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'worker checksum claim must not become central identity verification';
  END IF;
  IF (SELECT status FROM public.product_extraction_queue WHERE id=v_queue_id) <> 'completed'
     OR (SELECT attempts FROM public.product_extraction_queue WHERE id=v_queue_id) <> 1 THEN
    RAISE EXCEPTION 'central product extraction queue was not completed exactly once';
  END IF;
  IF (SELECT materialization_status FROM public.scraper_cluster_inbox WHERE event_id=v_event_id) <> 'materialized' THEN
    RAISE EXCEPTION 'inbox event was not marked materialized';
  END IF;
  IF (SELECT count(*) FROM public.scraper_cluster_result_receipts
      WHERE source_shard_id=v_shard AND idempotency_key='product-extraction:'||v_queue_id::text||':1') <> 1 THEN
    RAISE EXCEPTION 'result receipt was not written exactly once';
  END IF;

  -- Same stable result key and identical payload is a harmless duplicate.
  v_duplicate := public.accept_scraper_cluster_inbox_event(
    gen_random_uuid(),v_shard,'product.extraction.completed',v_domain,v_payload
  );
  IF v_duplicate->>'status' IS DISTINCT FROM 'duplicate' THEN
    RAISE EXCEPTION 'identical repeated result was not deduplicated: %',v_duplicate;
  END IF;

  -- Reusing the same result key with different bytes is a hard conflict.
  v_conflict := public.accept_scraper_cluster_inbox_event(
    gen_random_uuid(),v_shard,'product.extraction.completed',v_domain,
    jsonb_set(v_payload,'{extraction,name}','"Conflicting product name"'::jsonb)
  );
  IF v_conflict->>'status' IS DISTINCT FROM 'idempotency_conflict' THEN
    RAISE EXCEPTION 'conflicting duplicate result was not rejected: %',v_conflict;
  END IF;

  -- Failure results advance the coordinator queue attempt and preserve retries.
  INSERT INTO public.product_extraction_queue(
    url,status,attempts,max_attempts,next_attempt_at
  ) VALUES ('https://result-materializer.test/products/retry-item','pending',0,3,now())
  RETURNING id INTO v_failure_queue_id;

  v_result := public.accept_scraper_cluster_inbox_event(
    v_failure_event_id,v_shard,'product.extraction.failed',v_domain,
    jsonb_build_object(
      'schema_version',1,
      'idempotency_key','product-extraction:'||v_failure_queue_id::text||':1',
      'task_id',v_failure_queue_id,
      'task_attempt',1,
      'url','https://result-materializer.test/products/retry-item',
      'retry_after_seconds',120,
      'error',jsonb_build_object('code','fetch_timeout','message','fixture timeout')
    )
  );
  IF v_result->>'status' IS DISTINCT FROM 'accepted' THEN
    RAISE EXCEPTION 'failure event was not accepted: %',v_result;
  END IF;
  SELECT * INTO v_claim
  FROM public.claim_scraper_cluster_inbox_events(10,60)
  WHERE event_id=v_failure_event_id;
  v_result := public.materialize_scraper_cluster_inbox_event(
    v_failure_event_id,v_claim.materialization_lease_token
  );
  IF v_result->'outcome'->>'status' IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'retryable failure did not return queue to pending: %',v_result;
  END IF;
  IF (SELECT attempts FROM public.product_extraction_queue WHERE id=v_failure_queue_id) <> 1
     OR (SELECT status FROM public.product_extraction_queue WHERE id=v_failure_queue_id) <> 'pending'
     OR (SELECT next_attempt_at <= now() FROM public.product_extraction_queue WHERE id=v_failure_queue_id) THEN
    RAISE EXCEPTION 'failed extraction attempt retry state is incorrect';
  END IF;

  -- Explicit terminal failures (e.g. robots_disallow/403/404) must not
  -- re-enter the coordinator queue before max_attempts is exhausted.
  INSERT INTO public.product_extraction_queue(
    url,status,attempts,max_attempts,next_attempt_at
  ) VALUES ('https://result-materializer.test/products/blocked-item','pending',0,5,now())
  RETURNING id INTO v_terminal_queue_id;

  v_result := public.accept_scraper_cluster_inbox_event(
    v_terminal_event_id,v_shard,'product.extraction.failed',v_domain,
    jsonb_build_object(
      'schema_version',1,
      'idempotency_key','product-extraction:'||v_terminal_queue_id::text||':1',
      'task_id',v_terminal_queue_id,
      'task_attempt',1,
      'url','https://result-materializer.test/products/blocked-item',
      'retry_after_seconds',120,
      'error',jsonb_build_object('code','robots_disallow','message','robots disallowed','terminal',true)
    )
  );
  SELECT * INTO v_claim
  FROM public.claim_scraper_cluster_inbox_events(10,60)
  WHERE event_id=v_terminal_event_id;
  v_result := public.materialize_scraper_cluster_inbox_event(
    v_terminal_event_id,v_claim.materialization_lease_token
  );
  IF v_result->'outcome'->>'status' IS DISTINCT FROM 'failed'
     OR (SELECT status FROM public.product_extraction_queue WHERE id=v_terminal_queue_id) <> 'failed'
     OR (SELECT attempts FROM public.product_extraction_queue WHERE id=v_terminal_queue_id) <> 1 THEN
    RAISE EXCEPTION 'terminal worker failure incorrectly returned to pending: %',v_result;
  END IF;

  -- Unsupported inbound event types remain durable but are not claimed by the
  -- extraction materializer, instead of being silently discarded.
  v_result := public.accept_scraper_cluster_inbox_event(
    gen_random_uuid(),v_shard,'strategy.observed',v_domain,
    jsonb_build_object('schema_version',1,'idempotency_key','strategy-fixture-001','observation',jsonb_build_object('method','fixture'))
  );
  SELECT count(*) INTO v_unsupported_count
  FROM public.claim_scraper_cluster_inbox_events(100,60)
  WHERE event_type='strategy.observed';
  IF v_unsupported_count <> 0 THEN
    RAISE EXCEPTION 'unsupported event was incorrectly claimed by extraction projector';
  END IF;

  IF has_function_privilege('anon','public.materialize_scraper_cluster_inbox_event(uuid,uuid)','EXECUTE')
     OR has_function_privilege('authenticated','public.materialize_scraper_cluster_inbox_event(uuid,uuid)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.materialize_scraper_cluster_inbox_event(uuid,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'materializer must be service_role-only';
  END IF;
END;
$materializer_test$;

ROLLBACK;

SELECT 'idempotent product result inbox materializer passed' AS result;
