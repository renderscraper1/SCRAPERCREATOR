SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

-- Worker projects start with no autonomous queue processing. This migration
-- provisions a least-privilege worker token in Vault and a heartbeat-only
-- pg_cron job. It never changes runtime status from standby and never runs
-- extraction or catalog work.

DO $extensions$
BEGIN
  IF to_regclass('cron.job') IS NULL THEN
    EXECUTE 'CREATE EXTENSION IF NOT EXISTS pg_cron';
  END IF;
  IF to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') IS NULL THEN
    EXECUTE 'CREATE EXTENSION IF NOT EXISTS pg_net WITH SCHEMA extensions';
  END IF;
END;
$extensions$;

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

CREATE OR REPLACE FUNCTION public.send_scraper_cluster_worker_heartbeat()
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private, vault, net'
SET lock_timeout = '1500ms'
SET statement_timeout = '10s'
AS $function$
DECLARE
  v_runtime private.scraper_worker_runtime%ROWTYPE;
  v_token text;
  v_request_id bigint;
  v_url text;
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
        'autonomous_processing',false
      ),
      'health',jsonb_build_object(
        'runtime_status',v_runtime.status,
        'heartbeat_only',true,
        'active_extraction_jobs',0,
        'active_category_pages',0
      )
    ),
    timeout_milliseconds := 5000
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

CREATE OR REPLACE FUNCTION public.provision_scraper_cluster_worker_identity(
  p_shard_id text,
  p_project_url text,
  p_worker_version text DEFAULT 'worker-runtime-v1'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private, vault, extensions, cron'
SET lock_timeout = '1500ms'
SET statement_timeout = '15s'
AS $function$
DECLARE
  v_runtime private.scraper_worker_runtime%ROWTYPE;
  v_token text;
  v_project_url text;
  v_project_ref text;
  v_token_hash text;
  v_job_id bigint;
BEGIN
  IF p_shard_id IS NULL OR p_shard_id !~ '^[a-z][a-z0-9_-]{1,47}$' THEN
    RAISE EXCEPTION 'invalid_worker_shard_id';
  END IF;
  IF p_project_url IS NULL
     OR p_project_url !~ '^https://[a-z0-9]{20}[.]supabase[.]co$' THEN
    RAISE EXCEPTION 'invalid_worker_project_url';
  END IF;
  v_project_ref := substring(p_project_url from '^https://([a-z0-9]{20})[.]supabase[.]co$');
  IF p_worker_version IS NULL OR length(btrim(p_worker_version))=0 OR length(p_worker_version)>80 THEN
    RAISE EXCEPTION 'invalid_worker_version';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('scrapercreator:worker-identity:'||p_shard_id,0));

  SELECT * INTO v_runtime
  FROM private.scraper_worker_runtime
  WHERE singleton
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'worker_runtime_row_missing';
  END IF;
  IF v_runtime.shard_id IS NOT NULL AND v_runtime.shard_id <> p_shard_id THEN
    RAISE EXCEPTION 'worker_project_already_bound_to_another_shard';
  END IF;
  IF v_runtime.status NOT IN ('standby','disabled') THEN
    RAISE EXCEPTION 'worker_must_be_standby_before_identity_provisioning';
  END IF;

  SELECT decrypted_secret INTO v_token
  FROM vault.decrypted_secrets
  WHERE name='scraper_cluster_worker_token'
  LIMIT 1;

  IF v_token IS NULL THEN
    v_token := 'scw_' || encode(extensions.gen_random_bytes(32),'hex');
    PERFORM vault.create_secret(
      v_token,
      'scraper_cluster_worker_token',
      'Dedicated SCRAPERCREATOR shard token. Used for extractor worker auth and coordinator heartbeat.'
    );
  ELSIF length(v_token)<40 THEN
    RAISE EXCEPTION 'existing_worker_token_invalid';
  END IF;

  SELECT decrypted_secret INTO v_project_url
  FROM vault.decrypted_secrets
  WHERE name='scraper_cluster_worker_project_url'
  LIMIT 1;

  IF v_project_url IS NULL THEN
    PERFORM vault.create_secret(
      p_project_url,
      'scraper_cluster_worker_project_url',
      'Worker Supabase project URL used only for the local heartbeat scheduler.'
    );
    v_project_url := p_project_url;
  ELSIF v_project_url <> p_project_url THEN
    RAISE EXCEPTION 'worker_project_url_secret_mismatch';
  END IF;

  v_token_hash := encode(extensions.digest(convert_to(v_token,'UTF8'),'sha256'),'hex');

  INSERT INTO private.worker_auth_tokens(token_hash,token_name,is_active)
  VALUES (v_token_hash,'scraper_cluster_worker',true)
  ON CONFLICT (token_hash) DO UPDATE
    SET token_name='scraper_cluster_worker',is_active=true;

  UPDATE private.scraper_worker_runtime
  SET shard_id=p_shard_id,
      coordinator_project_ref='dqbutacrhqqdlvcaheuh',
      worker_version=p_worker_version,
      schema_version=1,
      status='standby',
      registered_at=coalesce(registered_at,now()),
      updated_at=now()
  WHERE singleton;

  v_job_id := cron.schedule(
    'scraper-cluster-heartbeat',
    '* * * * *',
    'SELECT public.send_scraper_cluster_worker_heartbeat();'
  );

  RETURN jsonb_build_object(
    'provisioned',true,
    'shard_id',p_shard_id,
    'project_ref',v_project_ref,
    'project_url',p_project_url,
    'token_hash',v_token_hash,
    'token_secret_name','scraper_cluster_worker_token',
    'token_returned',false,
    'runtime_status','standby',
    'heartbeat_cron_job_id',v_job_id,
    'heartbeat_schedule','* * * * *',
    'processing_enabled',false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.send_scraper_cluster_worker_heartbeat()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.send_scraper_cluster_worker_heartbeat()
  TO service_role, postgres;

REVOKE ALL ON FUNCTION public.provision_scraper_cluster_worker_identity(text,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.provision_scraper_cluster_worker_identity(text,text,text)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
