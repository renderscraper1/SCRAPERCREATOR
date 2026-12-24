BEGIN;

DO $command_consumer_test$
DECLARE
  v_config jsonb;
  v_publisher jsonb;
  v_runtime_capabilities jsonb;
  v_request_id bigint;
  v_job_id bigint;
  v_function_definition text;
BEGIN
  UPDATE private.scraper_worker_runtime
  SET shard_id='worker-command-test',
      coordinator_project_ref='dqbutacrhqqdlvcaheuh',
      worker_version='worker-runtime-test',
      status='standby',
      command_consuming_enabled=false,
      result_publishing_enabled=false,
      last_runtime_success_at=NULL,
      updated_at=now()
  WHERE singleton;
  IF NOT FOUND THEN RAISE EXCEPTION 'worker_runtime_singleton_missing'; END IF;

  INSERT INTO vault.decrypted_secrets(name,decrypted_secret)
  VALUES
    ('scraper_cluster_worker_token','scw_test_only_token_1234567890123456789012345678901234567890'),
    ('scraper_cluster_worker_project_url','https://yolqqgnlbjbfeuzjehbz.supabase.co')
  ON CONFLICT (name) DO UPDATE SET decrypted_secret=EXCLUDED.decrypted_secret;

  SELECT public.get_scraper_cluster_command_consumer_config() INTO v_config;
  IF v_config->>'available' IS DISTINCT FROM 'true'
     OR v_config->>'enabled' IS DISTINCT FROM 'false'
     OR v_config->'coordinator_token' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'disabled command consumer leaked token or enabled itself';
  END IF;

  SELECT public.get_scraper_cluster_result_publisher_config() INTO v_publisher;
  IF v_publisher->>'available' IS DISTINCT FROM 'true'
     OR v_publisher->>'publishing_enabled' IS DISTINCT FROM 'false'
     OR v_publisher->'coordinator_token' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'disabled result publisher leaked token or enabled itself';
  END IF;

  UPDATE private.scraper_worker_runtime
  SET command_consuming_enabled=true
  WHERE singleton;

  SELECT public.get_scraper_cluster_command_consumer_config() INTO v_config;
  IF v_config->>'enabled' IS DISTINCT FROM 'true'
     OR v_config->>'shard_id' IS DISTINCT FROM 'worker-command-test'
     OR v_config->>'coordinator_token' IS DISTINCT FROM 'scw_test_only_token_1234567890123456789012345678901234567890' THEN
    RAISE EXCEPTION 'enabled command consumer did not return its authenticated identity';
  END IF;

  v_request_id := public.send_scraper_cluster_worker_heartbeat();
  IF v_request_id IS NULL THEN RAISE EXCEPTION 'worker heartbeat did not enqueue'; END IF;
  SELECT body->'capabilities' INTO v_runtime_capabilities
  FROM net.requests WHERE request_id=v_request_id;
  IF v_runtime_capabilities->>'autonomous_processing' IS DISTINCT FROM 'false'
     OR v_runtime_capabilities->>'runtime_ready' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'worker advertised readiness before result publishing and runtime cron were enabled';
  END IF;

  UPDATE private.scraper_worker_runtime
  SET result_publishing_enabled=true
  WHERE singleton;
  SELECT public.get_scraper_cluster_result_publisher_config() INTO v_publisher;
  IF v_publisher->>'publishing_enabled' IS DISTINCT FROM 'true'
     OR v_publisher->>'coordinator_token' IS DISTINCT FROM 'scw_test_only_token_1234567890123456789012345678901234567890' THEN
    RAISE EXCEPTION 'enabled result publisher missing authenticated identity';
  END IF;

  SELECT jobid INTO v_job_id FROM cron.job WHERE jobname='scraper-cluster-worker-runtime';
  IF v_job_id IS NULL OR
     (SELECT active FROM cron.job WHERE jobid=v_job_id) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'worker runtime cron must be created inactive';
  END IF;

  v_request_id := public.send_scraper_cluster_worker_heartbeat();
  SELECT body->'capabilities' INTO v_runtime_capabilities
  FROM net.requests WHERE request_id=v_request_id;
  IF v_runtime_capabilities->>'autonomous_processing' IS DISTINCT FROM 'false'
     OR v_runtime_capabilities->>'runtime_ready' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'worker advertised runtime readiness while its consumer cron was inactive';
  END IF;

  UPDATE cron.job SET active=true WHERE jobid=v_job_id;
  v_request_id := public.send_scraper_cluster_worker_heartbeat();
  SELECT body->'capabilities' INTO v_runtime_capabilities
  FROM net.requests WHERE request_id=v_request_id;
  IF v_runtime_capabilities->>'autonomous_processing' IS DISTINCT FROM 'false'
     OR v_runtime_capabilities->>'runtime_ready' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'worker must advertise canary runtime readiness but not autonomy before the first successful tick';
  END IF;

  PERFORM public.record_scraper_cluster_worker_runtime_success();
  v_request_id := public.send_scraper_cluster_worker_heartbeat();
  SELECT body->'capabilities' INTO v_runtime_capabilities
  FROM net.requests WHERE request_id=v_request_id;
  IF v_runtime_capabilities->>'autonomous_processing' IS DISTINCT FROM 'true'
     OR v_runtime_capabilities->>'runtime_ready' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'worker did not advertise autonomous and runtime-ready capabilities after a successful tick';
  END IF;

  UPDATE private.scraper_worker_runtime
  SET last_runtime_success_at=now()-interval '3 minutes'
  WHERE singleton;
  v_request_id := public.send_scraper_cluster_worker_heartbeat();
  SELECT body->'capabilities' INTO v_runtime_capabilities
  FROM net.requests WHERE request_id=v_request_id;
  IF v_runtime_capabilities->>'autonomous_processing' IS DISTINCT FROM 'false'
     OR v_runtime_capabilities->>'runtime_ready' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'stale runtime success must clear autonomy but preserve canary runtime readiness';
  END IF;

  SELECT pg_get_functiondef('public.get_scraper_cluster_command_consumer_config()'::regprocedure)
  INTO v_function_definition;
  IF position('CASE WHEN v_enabled THEN v_token ELSE NULL END' in v_function_definition)=0 THEN
    RAISE EXCEPTION 'command consumer token must be conditional on explicit activation';
  END IF;

  IF has_function_privilege('anon','public.get_scraper_cluster_command_consumer_config()','EXECUTE')
     OR has_function_privilege('authenticated','public.get_scraper_cluster_command_consumer_config()','EXECUTE')
     OR NOT has_function_privilege('service_role','public.get_scraper_cluster_command_consumer_config()','EXECUTE') THEN
    RAISE EXCEPTION 'command consumer RPC privilege boundary invalid';
  END IF;

  SELECT pg_get_functiondef('public.send_scraper_cluster_worker_heartbeat()'::regprocedure)
  INTO v_function_definition;
  IF position('timeout_milliseconds := 30000' in v_function_definition)=0 THEN
    RAISE EXCEPTION 'worker heartbeat must allow 30 seconds for pg_net DNS/network latency';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='product_extraction_queue'
      AND column_name='cluster_category_context'
      AND data_type='jsonb'
  ) THEN
    RAISE EXCEPTION 'worker queue must store coordinator category context as JSONB metadata';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.product_extraction_queue'::regclass
      AND conname ILIKE '%cluster_category_context%'
  ) THEN
    RAISE EXCEPTION 'cluster category context must not be modeled as a worker-local foreign key';
  END IF;
END;
$command_consumer_test$;

ROLLBACK;

SELECT 'worker command consumer activation gate, vault-token isolation, heartbeat capability and dormant cron tests passed' AS result;
