-- Give the staggered worker heartbeat more room for slow pg_net DNS resolution.
-- Worker runtime and canary/global activation gates are unchanged.
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

CREATE OR REPLACE FUNCTION public.send_scraper_cluster_worker_heartbeat()
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog, public, private, vault, net'
SET lock_timeout TO '1500ms'
SET statement_timeout TO '10s'
AS $function$
DECLARE
  v_runtime private.scraper_worker_runtime%ROWTYPE;
  v_token text;
  v_request_id bigint;
  v_url text;
  v_runtime_ready boolean;
  v_autonomous boolean;
BEGIN
  SELECT * INTO v_runtime
  FROM private.scraper_worker_runtime
  WHERE singleton
  FOR SHARE;

  IF NOT FOUND OR v_runtime.shard_id IS NULL
     OR v_runtime.status IN ('disabled','draining') THEN
    RETURN NULL;
  END IF;

  SELECT decrypted_secret INTO v_token
  FROM vault.decrypted_secrets
  WHERE name='scraper_cluster_worker_token'
  LIMIT 1;

  IF v_token IS NULL OR length(v_token) < 40 THEN
    RAISE EXCEPTION 'scraper_cluster_worker_token_missing';
  END IF;

  v_runtime_ready := (
    v_runtime.command_consuming_enabled
    AND v_runtime.result_publishing_enabled
    AND v_runtime.status IN ('standby','healthy')
    AND EXISTS (
      SELECT 1 FROM cron.job
      WHERE jobname='scraper-cluster-worker-runtime'
        AND active
    )
  );

  -- The first canary tick must be allowed to claim from an explicitly
  -- allowlisted domain before a prior successful tick exists. Global mode
  -- still requires this stricter, recent-success capability.
  v_autonomous := (
    v_runtime_ready
    AND coalesce(
      v_runtime.last_runtime_success_at > now() - interval '150 seconds',
      false
    )
  );

  v_url := 'https://' || v_runtime.coordinator_project_ref ||
    '.supabase.co/functions/v1/scraper-cluster-coordinator/v1/heartbeat';

  v_request_id := net.http_post(
    url := v_url,
    headers := jsonb_build_object(
      'Content-Type','application/json',
      'x-shard-id',v_runtime.shard_id,
      'x-shard-token',v_token
    ),
    body := jsonb_build_object(
      'schema_version',v_runtime.schema_version,
      'worker_version',coalesce(nullif(v_runtime.worker_version,''),'worker-runtime-v1'),
      'capabilities',jsonb_build_object(
        'data_import',true,
        'product_extractor',true,
        'catalog_discovery',true,
        'runtime_ready',v_runtime_ready,
        'autonomous_processing',v_autonomous
      ),
      'health',jsonb_build_object(
        'runtime_status',v_runtime.status,
        'heartbeat_only',NOT v_autonomous,
        'active_extraction_jobs',0,
        'active_category_pages',0
      )
    ),
    timeout_milliseconds := 30000
  );

  INSERT INTO private.scraper_cluster_worker_scheduler_state(
    singleton,last_heartbeat_queued_at,last_heartbeat_request_id,updated_at
  ) VALUES (true,now(),v_request_id,now())
  ON CONFLICT (singleton) DO UPDATE
  SET last_heartbeat_queued_at=EXCLUDED.last_heartbeat_queued_at,
      last_heartbeat_request_id=EXCLUDED.last_heartbeat_request_id,
      updated_at=EXCLUDED.updated_at;

  RETURN v_request_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.send_scraper_cluster_worker_heartbeat()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.send_scraper_cluster_worker_heartbeat()
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
