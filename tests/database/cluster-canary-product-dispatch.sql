BEGIN;

DO $canary_test$
DECLARE
  v_assigned integer;
  v_route_shard text;
  v_second_route_shard text;
  v_sticky_shard text;
  v_dispatched integer;
  v_claimed integer;
  v_local_claimed integer;
  v_local_outside integer;
  v_second_task_id uuid;
  v_second_command_key text;
BEGIN
  UPDATE public.scraper_cluster_config
  SET distributed_enabled=false,
      canary_enabled=true,
      canary_domains=ARRAY['canary-store.example','second-canary-store.example'],
      updated_at=now()
  WHERE singleton;

  INSERT INTO public.scraper_cluster_shards(
    shard_id,project_ref,project_url,region,status,schema_version,
    worker_version,capacity_weight,token_hash,capabilities,heartbeat_at
  ) VALUES
    ('worker_canary_a','aaaaaaaaaaaaaaaaaaaa','https://aaaaaaaaaaaaaaaaaaaa.supabase.co','sa-east-1','healthy',1,'worker-test',1,repeat('a',64),jsonb_build_object('runtime_ready',true,'autonomous_processing',false),now()),
    ('worker_canary_b','bbbbbbbbbbbbbbbbbbbb','https://bbbbbbbbbbbbbbbbbbbb.supabase.co','sa-east-1','healthy',1,'worker-test',1,repeat('b',64),jsonb_build_object('runtime_ready',true,'autonomous_processing',false),now()),
    ('worker_canary_c','cccccccccccccccccccc','https://cccccccccccccccccccc.supabase.co','sa-east-1','healthy',1,'worker-test',1,repeat('c',64),jsonb_build_object('runtime_ready',true,'autonomous_processing',false),now()),
    ('worker_canary_d','dddddddddddddddddddd','https://dddddddddddddddddddd.supabase.co','sa-east-1','healthy',1,'worker-test',1,repeat('d',64),jsonb_build_object('runtime_ready',true,'autonomous_processing',false),now())
  ON CONFLICT (shard_id) DO UPDATE SET
    status='healthy',schema_version=1,heartbeat_at=now(),capacity_weight=1,
    capabilities=EXCLUDED.capabilities;

  INSERT INTO public.site_categories(
    id,domain,canonical_url,name,signals
  ) VALUES (
    '00000000-0000-4000-8000-000000000001',
    'canary-store.example',
    'https://canary-store.example/categories/validated',
    'Validated Test Category',
    jsonb_build_object(
      'breadcrumb_path',jsonb_build_array('Root Category','Validated Test Category'),
      'breadcrumb_source','html_breadcrumbs'
    )
  )
  ON CONFLICT (id) DO UPDATE SET
    domain=EXCLUDED.domain,
    canonical_url=EXCLUDED.canonical_url,
    name=EXCLUDED.name,
    signals=EXCLUDED.signals;

  INSERT INTO public.product_extraction_queue(
    url,category_id,discovered_from,status,attempts,max_attempts,next_attempt_at,locked_at,last_error
  ) VALUES
    ('https://canary-store.example/products/one','00000000-0000-4000-8000-000000000001',
      'https://canary-store.example/categories/validated','pending',0,4,now(),NULL,NULL),
    ('https://canary-store.example/products/two','00000000-0000-4000-8000-000000000001',
      'https://canary-store.example/categories/validated','pending',0,7,now(),NULL,NULL),
    ('https://second-canary-store.example/products/one',NULL,NULL,'pending',0,5,now(),NULL,NULL),
    ('https://outside-store.example/products/one',NULL,NULL,'pending',0,5,now(),NULL,NULL)
  ON CONFLICT (url) DO UPDATE SET
    status='pending',attempts=0,max_attempts=EXCLUDED.max_attempts,
    next_attempt_at=now(),locked_at=NULL,last_error=NULL;

  IF public.is_scraper_cluster_domain_enabled('https://www.canary-store.example/products/x') IS DISTINCT FROM true
     OR public.is_scraper_cluster_domain_enabled('canary-store.example') IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'allowlisted canary domain was not enabled for URL and normalized-domain inputs';
  END IF;

  IF public.is_scraper_cluster_worker_dispatch_ready(
       jsonb_build_object('runtime_ready',true,'autonomous_processing',false),false,true
     ) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'runtime-ready worker must be eligible for an explicit canary before its first successful tick';
  END IF;
  IF public.is_scraper_cluster_worker_dispatch_ready(
       jsonb_build_object('runtime_ready',true,'autonomous_processing',false),true,false
     ) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'runtime-ready but not autonomous worker must never be eligible for global distribution';
  END IF;
  IF public.is_scraper_cluster_domain_enabled('outside-store.example') IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'non-allowlisted domain passed the canary gate';
  END IF;

  v_assigned := public.assign_scraper_cluster_product_routes(100);
  IF v_assigned <> 2 THEN
    RAISE EXCEPTION 'canary route assignment expected two domains, got %',v_assigned;
  END IF;
  SELECT shard_id INTO v_route_shard
  FROM public.scraper_cluster_domain_routes
  WHERE domain='canary-store.example' AND status='active';
  SELECT shard_id INTO v_second_route_shard
  FROM public.scraper_cluster_domain_routes
  WHERE domain='second-canary-store.example' AND status='active';
  IF v_route_shard IS NULL OR v_second_route_shard IS NULL THEN
    RAISE EXCEPTION 'canary routes were not persisted for both domains';
  END IF;

  UPDATE public.scraper_cluster_shards
  SET capacity_weight=100
  WHERE shard_id <> v_route_shard;
  PERFORM public.assign_scraper_cluster_product_routes(100);
  SELECT shard_id INTO v_sticky_shard
  FROM public.scraper_cluster_domain_routes
  WHERE domain='canary-store.example';
  IF v_sticky_shard IS DISTINCT FROM v_route_shard THEN
    RAISE EXCEPTION 'existing canary domain route was silently rebalanced';
  END IF;

  v_dispatched := public.dispatch_scraper_cluster_product_jobs(10);
  IF v_dispatched <> 2 THEN
    RAISE EXCEPTION 'expected one task per canary domain, got %',v_dispatched;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.scraper_cluster_outbox o
    WHERE o.event_type='product.extract'
      AND o.domain='canary-store.example'
      AND o.payload->>'discovered_from'='https://canary-store.example/categories/validated'
      AND o.payload->'category_context'->>'category_id'='00000000-0000-4000-8000-000000000001'
      AND o.payload->'category_context'->>'category_name'='Validated Test Category'
      AND o.payload->'category_context'->>'category_url'='https://canary-store.example/categories/validated'
      AND o.payload->'category_context'->'breadcrumb_path'=
        jsonb_build_array('Root Category','Validated Test Category')
      AND o.payload->'category_context'->>'breadcrumb_source'='html_breadcrumbs'
  ) THEN
    RAISE EXCEPTION 'distributed product command did not carry the central category snapshot and discovery source';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.scraper_cluster_outbox o
    WHERE o.event_type='product.extract'
      AND o.domain='second-canary-store.example'
      AND coalesce(o.payload->'category_context','null'::jsonb)<>'null'::jsonb
  ) THEN
    RAISE EXCEPTION 'task without a central category must not receive a fabricated category context';
  END IF;
  IF (SELECT count(*) FROM public.scraper_cluster_outbox
      WHERE event_type='product.extract'
        AND domain IN ('canary-store.example','second-canary-store.example')) <> 2 THEN
    RAISE EXCEPTION 'canary product tasks were not written to coordinator outbox';
  END IF;
  IF EXISTS (
    SELECT domain FROM public.scraper_cluster_outbox
    WHERE event_type='product.extract'
      AND domain IN ('canary-store.example','second-canary-store.example')
    GROUP BY domain HAVING count(*) <> 1
  ) THEN
    RAISE EXCEPTION 'dispatcher allowed more than one in-flight product per domain';
  END IF;
  IF (SELECT count(*) FROM public.scraper_cluster_outbox
      WHERE domain='outside-store.example') <> 0 THEN
    RAISE EXCEPTION 'dispatcher created an outbox event outside canary allowlist';
  END IF;
  IF (SELECT count(*) FROM public.product_extraction_queue
      WHERE public.product_extraction_queue_domain(url)='canary-store.example'
        AND status='processing' AND attempts=0 AND locked_at IS NOT NULL) <> 1
     OR (SELECT count(*) FROM public.product_extraction_queue
         WHERE public.product_extraction_queue_domain(url)='canary-store.example'
           AND status='pending' AND attempts=0) <> 1 THEN
    RAISE EXCEPTION 'dispatcher must lease at most one central task per domain without incrementing the worker attempt';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.scraper_cluster_outbox o
    JOIN public.product_extraction_queue q ON q.id=(o.payload->>'task_id')::uuid
    WHERE o.domain IN ('canary-store.example','second-canary-store.example')
      AND (o.payload->>'max_attempts')::integer <> q.max_attempts
  ) THEN
    RAISE EXCEPTION 'max_attempts was not preserved in product command payload';
  END IF;

  INSERT INTO public.scraper_cluster_outbox(
    idempotency_key,target_shard_id,event_type,domain,payload
  ) VALUES (
    'non-canary-manual-command',v_route_shard,'product.extract','outside-store.example',
    jsonb_build_object('task_id','f0000000-0000-4000-8000-000000000001','url','https://outside-store.example/products/one')
  ) ON CONFLICT (idempotency_key) DO NOTHING;
  INSERT INTO public.scraper_cluster_outbox(
    idempotency_key,target_shard_id,event_type,domain,payload
  ) VALUES (
    'unsupported-catalog-command',v_route_shard,'catalog.discover','canary-store.example',
    jsonb_build_object('domain','canary-store.example')
  ) ON CONFLICT (idempotency_key) DO NOTHING;

  SELECT count(*) INTO v_claimed
  FROM public.claim_scraper_cluster_outbox(v_route_shard,20,90)
  WHERE domain='canary-store.example' AND event_type='product.extract';
  IF v_claimed <> 1 THEN
    RAISE EXCEPTION 'canary shard should claim exactly one product command for its domain, got %',v_claimed;
  END IF;
  IF (SELECT status FROM public.scraper_cluster_outbox
      WHERE idempotency_key='non-canary-manual-command') <> 'pending' THEN
    RAISE EXCEPTION 'non-canary event escaped domain gate during outbox claim';
  END IF;
  IF (SELECT status FROM public.scraper_cluster_outbox
      WHERE idempotency_key='unsupported-catalog-command') <> 'pending' THEN
    RAISE EXCEPTION 'catalog command was claimed before catalog worker runtime is implemented';
  END IF;

  -- A delivery which exhausted attempts can be safely requeued with the same
  -- command key after the central queue lease expires; the worker-side task ID
  -- is unchanged, so receiving it twice remains idempotent.
  SELECT id INTO v_second_task_id
  FROM public.product_extraction_queue
  WHERE url='https://second-canary-store.example/products/one';
  v_second_command_key := 'product-extraction-command:'||v_second_task_id::text||':1';
  UPDATE public.scraper_cluster_outbox
  SET status='dead',attempt_count=max_attempts,lease_token=NULL,lease_until=NULL
  WHERE idempotency_key=v_second_command_key;
  UPDATE public.product_extraction_queue
  SET status='processing',locked_at=now()-interval '11 minutes',next_attempt_at=now()
  WHERE id=v_second_task_id;

  v_dispatched := public.dispatch_scraper_cluster_product_jobs(10);
  IF v_dispatched <> 1 THEN
    RAISE EXCEPTION 'expected one redelivered product task after an exhausted command, got %',v_dispatched;
  END IF;
  IF (SELECT status FROM public.scraper_cluster_outbox
      WHERE idempotency_key=v_second_command_key) <> 'pending'
     OR (SELECT attempt_count FROM public.scraper_cluster_outbox
         WHERE idempotency_key=v_second_command_key) <> 0 THEN
    RAISE EXCEPTION 'dead coordinator command was not safely reset for idempotent delivery';
  END IF;

  SELECT count(*) INTO v_claimed
  FROM public.claim_scraper_cluster_outbox(v_second_route_shard,20,90)
  WHERE domain='second-canary-store.example' AND event_type='product.extract';
  IF v_claimed <> 1 THEN
    RAISE EXCEPTION 'second worker route failed to claim its redelivered product command';
  END IF;

  SELECT
    count(*) FILTER (WHERE public.product_extraction_queue_domain(q.url) IN ('canary-store.example','second-canary-store.example')),
    count(*) FILTER (WHERE public.product_extraction_queue_domain(q.url)='outside-store.example')
  INTO v_local_claimed,v_local_outside
  FROM public.claim_product_extraction_jobs(5) q;
  IF v_local_claimed <> 0 THEN
    RAISE EXCEPTION 'central local worker claimed a domain routed to a shard';
  END IF;
  IF v_local_outside <> 1 THEN
    RAISE EXCEPTION 'non-canary work should remain eligible to the central worker, claimed %',v_local_outside;
  END IF;

  UPDATE public.scraper_cluster_config
  SET canary_enabled=false, canary_domains='{}'::text[]
  WHERE singleton;
  IF public.is_scraper_cluster_domain_enabled('canary-store.example') IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'disabling canary left a domain enabled while global mode is off';
  END IF;
  UPDATE public.scraper_cluster_config
  SET distributed_enabled=true
  WHERE singleton;
  IF public.is_scraper_cluster_domain_enabled('outside-store.example') IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'global distributed mode must enable all domains';
  END IF;
  IF public.is_scraper_cluster_worker_dispatch_ready(
       jsonb_build_object('runtime_ready',true,'autonomous_processing',false),true,false
     ) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'global mode must continue rejecting workers with only runtime_ready';
  END IF;
END;
$canary_test$;

ROLLBACK;

SELECT 'domain-scoped product canary dispatch, one-task-per-domain fairness, sticky ownership, attempt preservation, idempotent command redelivery, outbox claim filtering and central/shard queue separation passed' AS result;
