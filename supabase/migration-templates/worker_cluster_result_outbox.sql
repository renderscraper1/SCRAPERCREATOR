-- Durable worker-side result outbox for coordinator materialization.
-- The outbox is intentionally dormant until result_publishing_enabled is
-- explicitly enabled per worker after coordinator routing and cutover checks.
SET lock_timeout = '1500ms';
SET statement_timeout = '30s';

ALTER TABLE private.scraper_worker_runtime
  ADD COLUMN IF NOT EXISTS result_publishing_enabled boolean NOT NULL DEFAULT false;

CREATE TABLE IF NOT EXISTS private.scraper_cluster_result_outbox (
  event_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  source_shard_id text NOT NULL,
  event_type text NOT NULL CHECK (event_type IN (
    'product.extraction.completed',
    'product.extraction.failed'
  )),
  domain text NOT NULL,
  idempotency_key text NOT NULL,
  payload jsonb NOT NULL CHECK (jsonb_typeof(payload) = 'object'),
  payload_sha256 text NOT NULL CHECK (payload_sha256 ~ '^[0-9a-f]{64}$'),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending','processing','retry','delivered','dead_letter')),
  attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  max_attempts integer NOT NULL DEFAULT 12 CHECK (max_attempts BETWEEN 1 AND 50),
  available_at timestamptz NOT NULL DEFAULT now(),
  lease_token uuid,
  lease_until timestamptz,
  last_error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  delivered_at timestamptz,
  UNIQUE (source_shard_id,idempotency_key)
);

CREATE INDEX IF NOT EXISTS scraper_cluster_result_outbox_ready_idx
  ON private.scraper_cluster_result_outbox(status,available_at,created_at)
  WHERE status IN ('pending','retry','processing');
CREATE INDEX IF NOT EXISTS scraper_cluster_result_outbox_domain_idx
  ON private.scraper_cluster_result_outbox(source_shard_id,domain,created_at DESC);

ALTER TABLE private.scraper_cluster_result_outbox ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.scraper_cluster_result_outbox FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON private.scraper_cluster_result_outbox TO service_role;

CREATE OR REPLACE FUNCTION public.get_scraper_cluster_result_publisher_config()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private, vault'
AS $function$
DECLARE
  v_runtime private.scraper_worker_runtime%ROWTYPE;
  v_token text;
BEGIN
  SELECT * INTO v_runtime
  FROM private.scraper_worker_runtime
  WHERE singleton;

  IF NOT FOUND OR v_runtime.shard_id IS NULL THEN
    RETURN jsonb_build_object('available',false,'publishing_enabled',false);
  END IF;

  IF v_runtime.result_publishing_enabled AND v_runtime.status IN ('standby','healthy') THEN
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
    'shard_id',v_runtime.shard_id,
    'coordinator_project_ref',v_runtime.coordinator_project_ref,
    'schema_version',v_runtime.schema_version,
    'worker_version',coalesce(v_runtime.worker_version,''),
    'runtime_status',v_runtime.status,
    'publishing_enabled',(v_runtime.result_publishing_enabled AND v_runtime.status IN ('standby','healthy')),
    'coordinator_token',CASE WHEN v_runtime.result_publishing_enabled THEN v_token ELSE NULL END
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_scraper_cluster_extraction_result(
  p_event_type text,
  p_domain text,
  p_payload jsonb,
  p_retry_after_seconds integer DEFAULT 60
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private, extensions'
SET lock_timeout = '1500ms'
SET statement_timeout = '10s'
AS $function$
DECLARE
  v_runtime private.scraper_worker_runtime%ROWTYPE;
  v_task_id uuid;
  v_task_attempt integer;
  v_url text;
  v_domain text;
  v_idempotency_key text;
  v_digest text;
  v_existing private.scraper_cluster_result_outbox%ROWTYPE;
  v_queue public.product_extraction_queue%ROWTYPE;
  v_inserted integer := 0;
  v_terminal boolean := false;
  v_retry_seconds integer;
  v_next_status text;
BEGIN
  IF p_event_type IS NULL OR p_event_type NOT IN ('product.extraction.completed','product.extraction.failed')
     OR p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'worker_result_event_type_or_payload_invalid';
  END IF;

  IF p_payload->>'schema_version' IS DISTINCT FROM '1'
     OR nullif(p_payload->>'task_id','') IS NULL
     OR nullif(p_payload->>'task_attempt','') IS NULL
     OR nullif(p_payload->>'url','') IS NULL
     OR nullif(p_payload->>'idempotency_key','') IS NULL THEN
    RAISE EXCEPTION 'worker_result_schema_v1_envelope_required';
  END IF;

  IF (p_payload->>'task_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR (p_payload->>'task_attempt') !~ '^[1-9][0-9]*$' THEN
    RAISE EXCEPTION 'worker_result_task_identity_invalid';
  END IF;

  v_task_id := (p_payload->>'task_id')::uuid;
  v_task_attempt := (p_payload->>'task_attempt')::integer;
  v_url := nullif(p_payload->>'url','');
  v_domain := lower(regexp_replace(btrim(coalesce(p_domain,'')),'^www[.]','','i'));
  v_idempotency_key := 'product-extraction:'||v_task_id::text||':'||v_task_attempt::text;

  IF length(v_idempotency_key) > 240
     OR p_payload->>'idempotency_key' IS DISTINCT FROM v_idempotency_key
     OR public.product_extraction_queue_domain(v_url) IS DISTINCT FROM v_domain
     OR v_domain = '' OR v_domain = 'unknown' THEN
    RAISE EXCEPTION 'worker_result_idempotency_or_domain_invalid';
  END IF;

  IF p_event_type='product.extraction.completed' THEN
    IF p_payload->'extraction' IS NULL
       OR jsonb_typeof(p_payload->'extraction') <> 'object'
       OR nullif(p_payload->'extraction'->>'status','') IS NULL
       OR p_payload->'extraction'->>'status' NOT IN ('complete','partial')
       OR nullif(p_payload->'extraction'->>'confidence','') IS NULL
       OR (p_payload->'extraction'->>'confidence')::numeric < 0
       OR (p_payload->'extraction'->>'confidence')::numeric > 1 THEN
      RAISE EXCEPTION 'worker_result_extraction_payload_invalid';
    END IF;
    IF p_payload->'extraction' ?| ARRAY[
      'url','domain','global_product_id','identity_candidate_id',
      'identity_status','identity_confidence','ean_verified'
    ] THEN
      RAISE EXCEPTION 'worker_result_contains_coordinator_owned_fields';
    END IF;
  ELSE
    IF p_payload->'error' IS NULL OR jsonb_typeof(p_payload->'error') <> 'object' THEN
      RAISE EXCEPTION 'worker_result_failure_error_object_required';
    END IF;
    v_terminal := coalesce((p_payload->'error'->>'terminal')::boolean,false);
  END IF;

  v_retry_seconds := greatest(1,least(coalesce(p_retry_after_seconds,60),86400));
  v_digest := encode(extensions.digest(convert_to(p_payload::text,'UTF8'),'sha256'),'hex');

  SELECT * INTO v_runtime
  FROM private.scraper_worker_runtime
  WHERE singleton
  FOR UPDATE;

  IF NOT FOUND OR v_runtime.shard_id IS NULL
     OR v_runtime.status IN ('disabled','draining') THEN
    RAISE EXCEPTION 'worker_result_runtime_not_available';
  END IF;

  SELECT * INTO v_existing
  FROM private.scraper_cluster_result_outbox
  WHERE source_shard_id=v_runtime.shard_id
    AND idempotency_key=v_idempotency_key
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.event_type <> p_event_type OR v_existing.payload_sha256 <> v_digest OR v_existing.domain <> v_domain THEN
      RAISE EXCEPTION 'worker_result_idempotency_payload_conflict';
    END IF;
    RETURN jsonb_build_object(
      'recorded',true,
      'duplicate',true,
      'event_id',v_existing.event_id,
      'idempotency_key',v_idempotency_key,
      'status',v_existing.status
    );
  END IF;

  SELECT * INTO v_queue
  FROM public.product_extraction_queue
  WHERE id=v_task_id
  FOR UPDATE;

  IF NOT FOUND OR v_queue.url <> v_url
     OR v_queue.status <> 'processing'
     OR v_queue.attempts <> v_task_attempt THEN
    RAISE EXCEPTION 'worker_result_queue_task_or_attempt_mismatch';
  END IF;

  INSERT INTO private.scraper_cluster_result_outbox(
    source_shard_id,event_type,domain,idempotency_key,payload,payload_sha256
  ) VALUES (
    v_runtime.shard_id,p_event_type,v_domain,v_idempotency_key,p_payload,v_digest
  )
  ON CONFLICT (source_shard_id,idempotency_key) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;

  IF v_inserted <> 1 THEN
    SELECT * INTO v_existing
    FROM private.scraper_cluster_result_outbox
    WHERE source_shard_id=v_runtime.shard_id
      AND idempotency_key=v_idempotency_key
    FOR UPDATE;
    IF NOT FOUND OR v_existing.event_type <> p_event_type OR v_existing.payload_sha256 <> v_digest OR v_existing.domain <> v_domain THEN
      RAISE EXCEPTION 'worker_result_idempotency_race_conflict';
    END IF;
    RETURN jsonb_build_object(
      'recorded',true,'duplicate',true,'event_id',v_existing.event_id,
      'idempotency_key',v_idempotency_key,'status',v_existing.status
    );
  END IF;

  IF p_event_type='product.extraction.completed' THEN
    UPDATE public.product_extraction_queue
    SET status='completed',locked_at=NULL,last_error=NULL,
        next_attempt_at=now(),updated_at=now()
    WHERE id=v_task_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'worker_result_queue_completion_failed'; END IF;
  ELSE
    v_next_status := CASE
      WHEN v_terminal OR v_queue.attempts >= v_queue.max_attempts THEN 'failed'
      ELSE 'pending'
    END;
    UPDATE public.product_extraction_queue
    SET status=v_next_status,
        locked_at=NULL,
        last_error=left(coalesce(p_payload->'error'->>'message','worker_extraction_failed'),2000),
        next_attempt_at=CASE WHEN v_next_status='pending' THEN now()+make_interval(secs=>v_retry_seconds) ELSE now() END,
        updated_at=now()
    WHERE id=v_task_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'worker_result_queue_failure_update_failed'; END IF;
  END IF;

  RETURN jsonb_build_object(
    'recorded',true,
    'duplicate',false,
    'event_id',(SELECT event_id FROM private.scraper_cluster_result_outbox
      WHERE source_shard_id=v_runtime.shard_id AND event_type=p_event_type AND idempotency_key=v_idempotency_key),
    'idempotency_key',v_idempotency_key,
    'payload_sha256',v_digest,
    'queue_status',CASE WHEN p_event_type='product.extraction.completed' THEN 'completed' ELSE v_next_status END
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.claim_scraper_cluster_result_outbox(
  p_limit integer DEFAULT 10,
  p_lease_seconds integer DEFAULT 60
)
RETURNS TABLE (
  event_id uuid,
  source_shard_id text,
  event_type text,
  domain text,
  idempotency_key text,
  payload jsonb,
  payload_sha256 text,
  status text,
  attempts integer,
  max_attempts integer,
  available_at timestamptz,
  lease_token uuid,
  lease_until timestamptz,
  last_error text,
  created_at timestamptz,
  delivered_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private'
SET lock_timeout = '1500ms'
SET statement_timeout = '10s'
AS $function$
DECLARE
  v_enabled boolean;
BEGIN
  SELECT (r.result_publishing_enabled AND r.status IN ('standby','healthy'))
  INTO v_enabled
  FROM private.scraper_worker_runtime AS r
  WHERE r.singleton
  FOR UPDATE;

  IF v_enabled IS DISTINCT FROM true THEN
    RETURN;
  END IF;

  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100
     OR p_lease_seconds IS NULL OR p_lease_seconds < 5 OR p_lease_seconds > 600 THEN
    RAISE EXCEPTION 'worker_result_outbox_claim_bounds_invalid';
  END IF;

  RETURN QUERY
  WITH candidates AS (
    SELECT o.event_id
    FROM private.scraper_cluster_result_outbox o
    WHERE o.available_at <= now()
      AND o.attempts < o.max_attempts
      AND (
        o.status IN ('pending','retry')
        OR (o.status='processing' AND o.lease_until <= now())
      )
    ORDER BY o.available_at,o.created_at,o.event_id
    FOR UPDATE SKIP LOCKED
    LIMIT p_limit
  )
  UPDATE private.scraper_cluster_result_outbox o
  SET status='processing',
      attempts=o.attempts+1,
      lease_token=gen_random_uuid(),
      lease_until=now()+make_interval(secs=>p_lease_seconds),
      last_error=NULL
  FROM candidates c
  WHERE o.event_id=c.event_id
  RETURNING o.*;
END;
$function$;

CREATE OR REPLACE FUNCTION public.ack_scraper_cluster_result_outbox(
  p_event_id uuid,
  p_lease_token uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, private'
AS $function$
BEGIN
  UPDATE private.scraper_cluster_result_outbox
  SET status='delivered',
      lease_token=NULL,
      lease_until=NULL,
      delivered_at=now(),
      last_error=NULL
  WHERE event_id=p_event_id
    AND status='processing'
    AND lease_token=p_lease_token;
  RETURN FOUND;
END;
$function$;

CREATE OR REPLACE FUNCTION public.release_scraper_cluster_result_outbox(
  p_event_id uuid,
  p_lease_token uuid,
  p_error text DEFAULT NULL,
  p_retry_seconds integer DEFAULT 30
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, private'
AS $function$
DECLARE
  v_event private.scraper_cluster_result_outbox%ROWTYPE;
  v_status text;
  v_delay integer;
BEGIN
  SELECT * INTO v_event
  FROM private.scraper_cluster_result_outbox
  WHERE event_id=p_event_id
  FOR UPDATE;

  IF NOT FOUND OR v_event.status <> 'processing'
     OR v_event.lease_token IS DISTINCT FROM p_lease_token THEN
    RETURN jsonb_build_object('released',false,'reason','lease_mismatch');
  END IF;

  v_status := CASE WHEN v_event.attempts >= v_event.max_attempts THEN 'dead_letter' ELSE 'retry' END;
  v_delay := greatest(5,least(coalesce(p_retry_seconds,30),86400));

  UPDATE private.scraper_cluster_result_outbox
  SET status=v_status,
      available_at=now()+make_interval(secs=>v_delay),
      lease_token=NULL,
      lease_until=NULL,
      last_error=left(coalesce(p_error,'coordinator_result_delivery_failed'),1000)
  WHERE event_id=p_event_id;

  RETURN jsonb_build_object('released',true,'status',v_status,'retry_after_seconds',v_delay);
END;
$function$;

REVOKE ALL ON FUNCTION public.get_scraper_cluster_result_publisher_config()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_scraper_cluster_extraction_result(text,text,jsonb,integer)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_scraper_cluster_result_outbox(integer,integer)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ack_scraper_cluster_result_outbox(uuid,uuid)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.release_scraper_cluster_result_outbox(uuid,uuid,text,integer)
  FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.get_scraper_cluster_result_publisher_config() TO service_role;
GRANT EXECUTE ON FUNCTION public.record_scraper_cluster_extraction_result(text,text,jsonb,integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_scraper_cluster_result_outbox(integer,integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.ack_scraper_cluster_result_outbox(uuid,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.release_scraper_cluster_result_outbox(uuid,uuid,text,integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;
