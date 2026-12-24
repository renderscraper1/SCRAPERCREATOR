BEGIN;

DO $worker_result_outbox_test$
DECLARE
  v_result jsonb;
  v_duplicate jsonb;
  v_config jsonb;
  v_claim record;
  v_outbox_count integer;
  v_queue_status text;
  v_attempts integer;
  v_conflict_seen boolean := false;
  v_invalid_payload_seen boolean := false;
  v_event_id uuid;
  v_lease uuid;
  v_token text;
  v_failure jsonb;
  v_success_payload jsonb;
  v_failure_payload jsonb;
  v_release jsonb;
  v_retry_status text;
BEGIN
  IF to_regclass('private.scraper_worker_runtime') IS NULL
     OR to_regclass('public.product_extraction_queue') IS NULL THEN
    RAISE EXCEPTION 'worker_result_outbox_prerequisite_schema_missing';
  END IF;

  UPDATE private.scraper_worker_runtime
  SET shard_id='worker-outbox-test',
      coordinator_project_ref='dqbutacrhqqdlvcaheuh',
      status='standby',
      result_publishing_enabled=false,
      updated_at=now()
  WHERE singleton;

  IF NOT FOUND THEN RAISE EXCEPTION 'worker_runtime_singleton_missing'; END IF;

  SELECT public.get_scraper_cluster_result_publisher_config() INTO v_config;
  IF v_config->>'available' IS DISTINCT FROM 'true'
     OR v_config->>'publishing_enabled' IS DISTINCT FROM 'false'
     OR v_config ? 'coordinator_token' AND v_config->'coordinator_token' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'disabled_worker_publisher_config_leaks_or_enables_token:%',v_config - 'coordinator_token';
  END IF;

  BEGIN
    PERFORM public.record_scraper_cluster_extraction_result(
      'product.extraction.completed',
      'outbox-test.example',
      jsonb_build_object(
        'schema_version',1,
        'task_id','a0000000-0000-4000-8000-000000000099',
        'task_attempt',1,
        'idempotency_key','product-extraction:a0000000-0000-4000-8000-000000000099:1',
        'url','https://outbox-test.example/product-invalid',
        'extraction',jsonb_build_object('confidence',0.5,'name','Missing status')
      )
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'worker_result_extraction_payload_invalid%' THEN RAISE; END IF;
    v_invalid_payload_seen := true;
  END;
  IF NOT v_invalid_payload_seen THEN
    RAISE EXCEPTION 'worker_success_event_without_status_was_accepted';
  END IF;

  INSERT INTO public.product_extraction_queue(id,url,status,attempts,max_attempts,next_attempt_at,locked_at,last_error)
  VALUES (
    'a0000000-0000-4000-8000-000000000001',
    'https://outbox-test.example/product-a',
    'processing',1,5,now(),now(),NULL
  )
  ON CONFLICT (id) DO UPDATE SET status='processing',attempts=1,max_attempts=5,locked_at=now(),last_error=NULL;

  v_success_payload := jsonb_build_object(
    'schema_version',1,
    'task_id','a0000000-0000-4000-8000-000000000001',
    'task_attempt',1,
    'idempotency_key','product-extraction:a0000000-0000-4000-8000-000000000001:1',
    'url','https://outbox-test.example/product-a',
    'extraction',jsonb_build_object(
      'status','complete',
      'confidence',0.98,
      'platform','woocommerce',
      'ean','7790001000008',
      'name','Outbox test product',
      'brand','Test brand',
      'category','Test category',
      'subcategory','Test subcategory',
      'image_url','https://outbox-test.example/image.webp',
      'price',1234.5,
      'currency','ARS',
      'evidence',jsonb_build_object('name',jsonb_build_object('method','jsonld','confidence',0.99)),
      'ai_used',false,
      'ai_input_tokens',0,
      'ai_output_tokens',0,
      'fetched_at',now()
    )
  );
  v_result := public.record_scraper_cluster_extraction_result(
    'product.extraction.completed','outbox-test.example',v_success_payload
  );

  IF v_result->>'recorded' IS DISTINCT FROM 'true'
     OR v_result->>'duplicate' IS DISTINCT FROM 'false'
     OR v_result->>'queue_status' IS DISTINCT FROM 'completed' THEN
    RAISE EXCEPTION 'worker_result_record_failed:%',v_result;
  END IF;

  SELECT status INTO v_queue_status
  FROM public.product_extraction_queue
  WHERE id='a0000000-0000-4000-8000-000000000001';
  IF v_queue_status <> 'completed' THEN
    RAISE EXCEPTION 'worker_queue_not_completed_atomically';
  END IF;

  SELECT count(*) INTO v_outbox_count
  FROM private.scraper_cluster_result_outbox
  WHERE idempotency_key='product-extraction:a0000000-0000-4000-8000-000000000001:1';
  IF v_outbox_count <> 1 THEN RAISE EXCEPTION 'worker_result_outbox_row_missing_or_duplicated'; END IF;

  v_duplicate := public.record_scraper_cluster_extraction_result(
    'product.extraction.completed','outbox-test.example',v_success_payload
  );
  IF v_duplicate->>'duplicate' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'worker_result_duplicate_not_idempotent:%',v_duplicate;
  END IF;

  BEGIN
    PERFORM public.record_scraper_cluster_extraction_result(
      'product.extraction.completed',
      'outbox-test.example',
      jsonb_build_object(
        'schema_version',1,'task_id','a0000000-0000-4000-8000-000000000001',
        'task_attempt',1,'idempotency_key','product-extraction:a0000000-0000-4000-8000-000000000001:1',
        'url','https://outbox-test.example/product-a',
        'extraction',jsonb_build_object('status','complete','confidence',0.1,'name','conflicting payload')
      )
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'worker_result_idempotency_payload_conflict%' THEN RAISE; END IF;
    v_conflict_seen := true;
  END;
  IF NOT v_conflict_seen THEN RAISE EXCEPTION 'worker_result_idempotency_conflict_not_rejected'; END IF;

  -- The same task attempt cannot be recorded as both completed and failed.
  v_conflict_seen := false;
  BEGIN
    PERFORM public.record_scraper_cluster_extraction_result(
      'product.extraction.failed',
      'outbox-test.example',
      jsonb_build_object(
        'schema_version',1,
        'task_id','a0000000-0000-4000-8000-000000000001',
        'task_attempt',1,
        'idempotency_key','product-extraction:a0000000-0000-4000-8000-000000000001:1',
        'url','https://outbox-test.example/product-a',
        'error',jsonb_build_object('code','late_failure','message','conflicting outcome','terminal',true)
      )
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'worker_result_idempotency_payload_conflict%' THEN RAISE; END IF;
    v_conflict_seen := true;
  END;
  IF NOT v_conflict_seen THEN RAISE EXCEPTION 'different_event_type_reused_same_task_attempt'; END IF;
  SELECT count(*) INTO v_outbox_count
  FROM private.scraper_cluster_result_outbox
  WHERE idempotency_key='product-extraction:a0000000-0000-4000-8000-000000000001:1';
  IF v_outbox_count <> 1 THEN
    RAISE EXCEPTION 'conflicting_event_type_created_second_outbox_row';
  END IF;

  -- The publisher cannot claim events until explicitly enabled.
  SELECT count(*) INTO v_outbox_count
  FROM public.claim_scraper_cluster_result_outbox(10,60);
  IF v_outbox_count <> 0 THEN RAISE EXCEPTION 'disabled_worker_publisher_claimed_events'; END IF;

  -- Provision a dummy Vault token in the isolated test database and enable
  -- the publishing flag only inside this rolled-back test transaction.
  INSERT INTO vault.secrets(name,secret,description)
  VALUES ('scraper_cluster_worker_token','scw_test_only_token_1234567890123456789012345678901234567890','test only')
  ON CONFLICT (name) DO UPDATE SET secret=EXCLUDED.secret;

  -- An accidentally enabled flag is still blocked when the runtime is draining/disabled.
  UPDATE private.scraper_worker_runtime
  SET result_publishing_enabled=true,status='disabled'
  WHERE singleton;
  SELECT public.get_scraper_cluster_result_publisher_config() INTO v_config;
  IF v_config->>'publishing_enabled' IS DISTINCT FROM 'false'
     OR v_config->'coordinator_token' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'disabled_runtime_exposed_publisher_token';
  END IF;
  SELECT count(*) INTO v_outbox_count
  FROM public.claim_scraper_cluster_result_outbox(10,60);
  IF v_outbox_count <> 0 THEN
    RAISE EXCEPTION 'disabled_runtime_claimed_result_events';
  END IF;

  UPDATE private.scraper_worker_runtime
  SET status='standby'
  WHERE singleton;
  SELECT public.get_scraper_cluster_result_publisher_config() INTO v_config;
  v_token := v_config->>'coordinator_token';
  IF v_config->>'publishing_enabled' IS DISTINCT FROM 'true'
     OR v_token IS NULL OR length(v_token) < 40 THEN
    RAISE EXCEPTION 'enabled_worker_publisher_config_missing_token';
  END IF;

  SELECT * INTO v_claim
  FROM public.claim_scraper_cluster_result_outbox(10,60)
  LIMIT 1;
  IF v_claim.event_id IS NULL OR v_claim.status <> 'processing' OR v_claim.lease_token IS NULL THEN
    RAISE EXCEPTION 'worker_result_outbox_claim_failed';
  END IF;

  IF public.ack_scraper_cluster_result_outbox(v_claim.event_id,v_claim.lease_token) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'worker_result_outbox_ack_failed';
  END IF;

  SELECT status INTO v_queue_status
  FROM private.scraper_cluster_result_outbox
  WHERE event_id=v_claim.event_id;
  IF v_queue_status <> 'delivered' THEN RAISE EXCEPTION 'worker_result_outbox_not_delivered'; END IF;

  INSERT INTO public.product_extraction_queue(id,url,status,attempts,max_attempts,next_attempt_at,locked_at,last_error)
  VALUES (
    'a0000000-0000-4000-8000-000000000002',
    'https://outbox-test.example/product-b',
    'processing',1,5,now(),now(),NULL
  )
  ON CONFLICT (id) DO UPDATE SET status='processing',attempts=1,max_attempts=5,locked_at=now(),last_error=NULL;

  v_failure_payload := jsonb_build_object(
    'schema_version',1,
    'task_id','a0000000-0000-4000-8000-000000000002',
    'task_attempt',1,
    'idempotency_key','product-extraction:a0000000-0000-4000-8000-000000000002:1',
    'url','https://outbox-test.example/product-b',
    'error',jsonb_build_object('code','http_503','message','temporary store failure','terminal',false),
    'retry_after_seconds',30
  );
  v_failure := public.record_scraper_cluster_extraction_result(
    'product.extraction.failed','outbox-test.example',v_failure_payload,30
  );

  SELECT status,attempts INTO v_queue_status,v_attempts
  FROM public.product_extraction_queue
  WHERE id='a0000000-0000-4000-8000-000000000002';
  IF v_queue_status <> 'pending' OR v_attempts <> 1 THEN
    RAISE EXCEPTION 'worker_failure_result_did_not_restore_retry_queue';
  END IF;

  SELECT * INTO v_claim
  FROM public.claim_scraper_cluster_result_outbox(10,60)
  WHERE event_type='product.extraction.failed'
  LIMIT 1;
  IF v_claim.event_id IS NULL THEN
    RAISE EXCEPTION 'worker_failure_result_outbox_claim_failed';
  END IF;
  v_release := public.release_scraper_cluster_result_outbox(
    v_claim.event_id,v_claim.lease_token,'simulated_coordinator_timeout',45
  );
  IF v_release->>'released' IS DISTINCT FROM 'true' OR v_release->>'status' IS DISTINCT FROM 'retry' THEN
    RAISE EXCEPTION 'worker_result_outbox_release_retry_failed:%',v_release;
  END IF;
  SELECT status INTO v_retry_status
  FROM private.scraper_cluster_result_outbox
  WHERE event_id=v_claim.event_id;
  IF v_retry_status <> 'retry' THEN
    RAISE EXCEPTION 'worker_result_outbox_retry_state_not_persisted';
  END IF;

  IF has_function_privilege('anon','public.record_scraper_cluster_extraction_result(text,text,jsonb,integer)','EXECUTE')
     OR has_function_privilege('authenticated','public.record_scraper_cluster_extraction_result(text,text,jsonb,integer)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.record_scraper_cluster_extraction_result(text,text,jsonb,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'worker_result_outbox_rpc_privileges_invalid';
  END IF;

  RAISE NOTICE 'BEGIN worker_result_outbox';
  RAISE NOTICE 'RESULT success_recorded=% duplicate=% failure_recorded=% publisher_claim=%',
    v_result->>'recorded',v_duplicate->>'duplicate',v_failure->>'recorded',v_claim.event_id;
END;
$worker_result_outbox_test$;

ROLLBACK;
