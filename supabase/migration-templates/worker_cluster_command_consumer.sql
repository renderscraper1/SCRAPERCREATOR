-- Dormant command consumer for distributed product extraction.
-- Heartbeat remains independent. The runtime cron is installed inactive and
-- must be explicitly enabled only after a domain canary is configured.
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

ALTER TABLE private.scraper_worker_runtime
  ADD COLUMN IF NOT EXISTS command_consuming_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS last_runtime_success_at timestamptz;

CREATE TABLE IF NOT EXISTS private.scraper_cluster_worker_scheduler_state (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  last_heartbeat_queued_at timestamptz,
  last_heartbeat_request_id bigint,
  updated_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO private.scraper_cluster_worker_scheduler_state(singleton)
VALUES (true)
ON CONFLICT (singleton) DO NOTHING;
ALTER TABLE private.scraper_cluster_worker_scheduler_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.scraper_cluster_worker_scheduler_state FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON private.scraper_cluster_worker_scheduler_state TO service_role;

CREATE OR REPLACE FUNCTION public.get_scraper_cluster_command_consumer_config()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public', 'private', 'vault'
AS $function$
DECLARE
  v_runtime private.scraper_worker_runtime%ROWTYPE;
  v_token text;
  v_enabled boolean;
BEGIN
  SELECT * INTO v_runtime
  FROM private.scraper_worker_runtime
  WHERE singleton;

  IF NOT FOUND OR v_runtime.shard_id IS NULL THEN
    RETURN jsonb_build_object('available',false,'enabled',false);
  END IF;

  v_enabled := (
    v_runtime.command_consuming_enabled
    AND v_runtime.status IN ('standby','healthy')
  );

  IF v_enabled THEN
    SELECT decrypted_secret INTO v_token
    FROM vault.decrypted_secrets
    WHERE name='scraper_cluster_worker_token'
    LIMIT 1;

    IF v_token IS NULL OR length(v_token) < 40 THEN
      RAISE EXCEPTION 'scraper_cluster_worker_token_missing';
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'available',true,
    'enabled',v_enabled,
    'shard_id',v_runtime.shard_id,
    'coordinator_project_ref',v_runtime.coordinator_project_ref,
    'schema_version',v_runtime.schema_version,
    'worker_version',coalesce(v_runtime.worker_version,''),
    'runtime_status',v_runtime.status,
    'coordinator_token',CASE WHEN v_enabled THEN v_token ELSE NULL END
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_scraper_cluster_command_consumer_config()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_scraper_cluster_command_consumer_config()
  TO service_role;

CREATE OR REPLACE FUNCTION public.record_scraper_cluster_worker_runtime_success()
RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public', 'private', 'cron'
SET lock_timeout = '1500ms'
SET statement_timeout = '5s'
AS $function$
DECLARE
  v_success_at timestamptz;
BEGIN
  UPDATE private.scraper_worker_runtime r
  SET last_runtime_success_at=now(),
      updated_at=now()
  WHERE r.singleton
    AND r.status IN ('standby','healthy')
    AND r.command_consuming_enabled
    AND r.result_publishing_enabled
    AND EXISTS (
      SELECT 1 FROM cron.job
      WHERE jobname='scraper-cluster-worker-runtime'
        AND active
    )
  RETURNING r.last_runtime_success_at INTO v_success_at;

  IF v_success_at IS NULL THEN
    RAISE EXCEPTION 'worker_runtime_success_gate_not_satisfied';
  END IF;
  RETURN v_success_at;
END;
$function$;

REVOKE ALL ON FUNCTION public.record_scraper_cluster_worker_runtime_success()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_scraper_cluster_worker_runtime_success()
  TO service_role;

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

-- Add one independent runtime tick per worker database. It does nothing while
-- command_consuming_enabled=false, and uses the existing worker auth token.
DO $schedule$
DECLARE
  v_job_id bigint;
BEGIN
  FOR v_job_id IN
    SELECT jobid FROM cron.job
    WHERE jobname='scraper-cluster-worker-runtime'
  LOOP
    PERFORM cron.unschedule(v_job_id);
  END LOOP;

  v_job_id := cron.schedule(
    'scraper-cluster-worker-runtime',
    '* * * * *',
    $command$
      select net.http_post(
        url := rtrim((
          select decrypted_secret
          from vault.decrypted_secrets
          where name='scraper_cluster_worker_project_url'
          limit 1
        ), '/') || '/functions/v1/universal-product-extractor',
        headers := jsonb_build_object(
          'Content-Type','application/json',
          'x-worker-token',(
            select decrypted_secret
            from vault.decrypted_secrets
            where name='scraper_cluster_worker_token'
            limit 1
          )
        ),
        body := '{"action":"process_cluster_worker","batch_size":2,"command_batch_size":2}'::jsonb,
        timeout_milliseconds := 120000
      ) as request_id;
    $command$
  );
  PERFORM cron.alter_job(v_job_id, active := false);
END
$schedule$;

RESET lock_timeout;
RESET statement_timeout;
