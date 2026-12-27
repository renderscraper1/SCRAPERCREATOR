DO $cleanup$
BEGIN
  DELETE FROM public.scraper_cluster_origin_request_budgets
  WHERE domain IN ('origin-budget-fixture.example','another-shop.example','origin-budget-owner.example');
  DELETE FROM public.product_extraction_queue
  WHERE id='f6fbd3f9-4e94-47c6-81a2-8d9f5192c2b7';
  DELETE FROM public.scraper_cluster_domain_routes
  WHERE domain IN ('origin-budget-fixture.example','origin-budget-owner.example');
  DELETE FROM public.scraper_cluster_shards
  WHERE shard_id='worker_budget';
END;
$cleanup$;

DO $test$
DECLARE
  first_result jsonb;
  second_result jsonb;
  other_domain_result jsonb;
  stricter_result jsonb;
  deferred_result jsonb;
  owner_result jsonb;
  owner_rejected boolean := false;
  wrong_owner_rejected boolean := false;
  next_attempt timestamptz;
  attempt_count_value integer;
  queue_status text;
  failed_closed boolean := false;
BEGIN
  IF has_table_privilege('anon','public.scraper_cluster_origin_request_budgets','SELECT')
     OR has_table_privilege('authenticated','public.scraper_cluster_origin_request_budgets','SELECT')
     OR has_function_privilege('anon','public.reserve_scraper_cluster_origin_request(text,integer,jsonb,text)','EXECUTE')
     OR has_function_privilege('authenticated','public.reserve_scraper_cluster_origin_request(text,integer,jsonb,text)','EXECUTE') THEN
    RAISE EXCEPTION 'public roles must not access origin budget state or reservation RPC';
  END IF;
  IF NOT has_function_privilege('service_role','public.reserve_scraper_cluster_origin_request(text,integer,jsonb,text)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.defer_scraper_cluster_product_task(uuid,text,text,text,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'service_role is missing origin budget RPC privileges';
  END IF;
  IF (SELECT relrowsecurity FROM pg_class WHERE oid='public.scraper_cluster_origin_request_budgets'::regclass) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'origin budget table must have RLS enabled';
  END IF;

  first_result := public.reserve_scraper_cluster_origin_request(
    'www.origin-budget-fixture.example', 5000,
    '{"crawl_delay_seconds":5,"request_rate":{"requests":1,"seconds":5},"content_signals":["ai-train=no"]}'::jsonb
  );
  IF first_result->>'granted' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'first origin request slot should be granted: %', first_result;
  END IF;
  IF first_result->>'domain' IS DISTINCT FROM 'origin-budget-fixture.example' THEN
    RAISE EXCEPTION 'origin domain normalization failed: %', first_result;
  END IF;

  second_result := public.reserve_scraper_cluster_origin_request(
    'origin-budget-fixture.example', 5000,
    '{"crawl_delay_seconds":5}'::jsonb
  );
  IF second_result->>'granted' IS DISTINCT FROM 'false'
     OR (second_result->>'retry_after_ms')::bigint < 1000 THEN
    RAISE EXCEPTION 'second immediate request should be deferred by the shared budget: %', second_result;
  END IF;

  other_domain_result := public.reserve_scraper_cluster_origin_request(
    'another-shop.example', 1000, '{}'::jsonb
  );
  IF other_domain_result->>'granted' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'one domain budget must not block another domain: %', other_domain_result;
  END IF;

  stricter_result := public.reserve_scraper_cluster_origin_request(
    'origin-budget-fixture.example', 10000, '{"crawl_delay_seconds":10}'::jsonb
  );
  IF stricter_result->>'granted' IS DISTINCT FROM 'false'
     OR (stricter_result->>'min_interval_ms')::integer <> 10000 THEN
    RAISE EXCEPTION 'a stricter policy must extend the previous reservation interval: %', stricter_result;
  END IF;

  INSERT INTO public.scraper_cluster_shards(
    shard_id,project_ref,project_url,region,status,schema_version,worker_version,capacity_weight,token_hash
  ) VALUES (
    'worker_budget','dddddddddddddddddddd','https://dddddddddddddddddddd.supabase.co',
    'test','healthy',1,'test',1,repeat('d',64)
  );
  INSERT INTO public.scraper_cluster_domain_routes(domain,shard_id)
  VALUES
    ('origin-budget-fixture.example','worker_budget'),
    ('origin-budget-owner.example','worker_budget');

  owner_result := public.reserve_scraper_cluster_origin_request(
    'origin-budget-owner.example', 1000, '{}'::jsonb, 'worker_budget'
  );
  IF owner_result->>'granted' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'active domain owner failed to reserve its own origin budget: %', owner_result;
  END IF;

  BEGIN
    PERFORM public.reserve_scraper_cluster_origin_request(
      'origin-budget-owner.example', 1000, '{}'::jsonb, NULL
    );
  EXCEPTION WHEN raise_exception THEN
    owner_rejected := true;
  END;
  IF NOT owner_rejected THEN
    RAISE EXCEPTION 'coordinator-local reservation must fail closed for an actively routed domain';
  END IF;

  BEGIN
    PERFORM public.reserve_scraper_cluster_origin_request(
      'origin-budget-owner.example', 1000, '{}'::jsonb, 'worker_other'
    );
  EXCEPTION WHEN raise_exception THEN
    wrong_owner_rejected := true;
  END;
  IF NOT wrong_owner_rejected THEN
    RAISE EXCEPTION 'a non-owner shard must not reserve a routed domain';
  END IF;

  INSERT INTO public.product_extraction_queue(
    id,url,status,attempts,max_attempts,next_attempt_at,locked_at,created_at,updated_at
  ) VALUES (
    'f6fbd3f9-4e94-47c6-81a2-8d9f5192c2b7',
    'https://origin-budget-fixture.example/products/42','processing',2,5,now(),
    now(),now(),now()
  );

  deferred_result := public.defer_scraper_cluster_product_task(
    'f6fbd3f9-4e94-47c6-81a2-8d9f5192c2b7',
    'origin-budget-fixture.example',
    'https://origin-budget-fixture.example/products/42',
    'worker_budget',
    45
  );
  IF deferred_result->>'deferred' IS DISTINCT FROM 'true'
     OR deferred_result->>'attempt_count_preserved' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'owned shard failed to defer the task without consuming an attempt: %', deferred_result;
  END IF;

  SELECT status,attempts,next_attempt_at
    INTO queue_status,attempt_count_value,next_attempt
  FROM public.product_extraction_queue
  WHERE id='f6fbd3f9-4e94-47c6-81a2-8d9f5192c2b7';
  IF queue_status <> 'pending' OR attempt_count_value <> 2 OR next_attempt < now()+interval '40 seconds' THEN
    RAISE EXCEPTION 'deferred task state or attempt count is incorrect';
  END IF;

  BEGIN
    PERFORM public.defer_scraper_cluster_product_task(
      'f6fbd3f9-4e94-47c6-81a2-8d9f5192c2b7',
      'origin-budget-fixture.example',
      'https://origin-budget-fixture.example/products/42',
      'worker_other',
      45
    );
  EXCEPTION WHEN raise_exception THEN
    failed_closed := true;
  END;
  IF NOT failed_closed THEN RAISE EXCEPTION 'a non-owner shard must not defer another shard domain'; END IF;
END;
$test$;

SELECT 'robots policy parsing and shared coordinator origin request budget tests passed' AS result;
