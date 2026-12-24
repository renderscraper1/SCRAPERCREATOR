SET lock_timeout = '2s';
SET statement_timeout = '30s';

-- Durable, idempotent worker-result ingestion. This phase intentionally
-- supports only extraction completion/failure. Other event types stay safely
-- pending until their table-specific materializers are implemented.

ALTER TABLE public.scraper_cluster_inbox
  ADD COLUMN IF NOT EXISTS idempotency_key text,
  ADD COLUMN IF NOT EXISTS payload_sha256 text,
  ADD COLUMN IF NOT EXISTS materialization_status text NOT NULL DEFAULT 'pending',
  ADD COLUMN IF NOT EXISTS materialization_attempts integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS materialization_max_attempts integer NOT NULL DEFAULT 8,
  ADD COLUMN IF NOT EXISTS materialization_available_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS materialization_lease_token uuid,
  ADD COLUMN IF NOT EXISTS materialization_lease_until timestamptz,
  ADD COLUMN IF NOT EXISTS materialized_at timestamptz,
  ADD COLUMN IF NOT EXISTS materialization_error text;

UPDATE public.scraper_cluster_inbox
SET idempotency_key = coalesce(nullif(payload->>'idempotency_key',''),event_id::text),
    payload_sha256 = encode(extensions.digest(convert_to(payload::text,'UTF8'),'sha256'),'hex')
WHERE idempotency_key IS NULL OR payload_sha256 IS NULL;

ALTER TABLE public.scraper_cluster_inbox
  ALTER COLUMN idempotency_key SET NOT NULL,
  ALTER COLUMN payload_sha256 SET NOT NULL;

DO $constraints$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.scraper_cluster_inbox'::regclass
      AND conname='scraper_cluster_inbox_materialization_status_check'
  ) THEN
    ALTER TABLE public.scraper_cluster_inbox
      ADD CONSTRAINT scraper_cluster_inbox_materialization_status_check
      CHECK (materialization_status IN ('pending','processing','retry','materialized','dead_letter'));
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.scraper_cluster_inbox'::regclass
      AND conname='scraper_cluster_inbox_materialization_attempts_check'
  ) THEN
    ALTER TABLE public.scraper_cluster_inbox
      ADD CONSTRAINT scraper_cluster_inbox_materialization_attempts_check
      CHECK (materialization_attempts >= 0 AND materialization_max_attempts BETWEEN 1 AND 20);
  END IF;
END;
$constraints$;

CREATE UNIQUE INDEX IF NOT EXISTS scraper_cluster_inbox_idempotency_uidx
  ON public.scraper_cluster_inbox(source_shard_id,event_type,idempotency_key);
CREATE INDEX IF NOT EXISTS scraper_cluster_inbox_materialization_claim_idx
  ON public.scraper_cluster_inbox(materialization_available_at,received_at)
  WHERE materialization_status IN ('pending','retry','processing');

CREATE TABLE IF NOT EXISTS public.scraper_cluster_result_receipts (
  event_id uuid PRIMARY KEY REFERENCES public.scraper_cluster_inbox(event_id) ON DELETE RESTRICT,
  source_shard_id text NOT NULL,
  event_type text NOT NULL,
  idempotency_key text NOT NULL,
  payload_sha256 text NOT NULL CHECK (payload_sha256 ~ '^[0-9a-f]{64}$'),
  outcome jsonb NOT NULL,
  materialized_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT scraper_cluster_result_receipts_idempotency_uq
    UNIQUE(source_shard_id,event_type,idempotency_key)
);
CREATE INDEX IF NOT EXISTS scraper_cluster_result_receipts_materialized_idx
  ON public.scraper_cluster_result_receipts(materialized_at DESC);

ALTER TABLE public.scraper_cluster_result_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.scraper_cluster_result_receipts FROM PUBLIC, anon, authenticated;
GRANT SELECT,INSERT ON public.scraper_cluster_result_receipts TO service_role;

CREATE OR REPLACE FUNCTION public.accept_scraper_cluster_inbox_event(
  p_event_id uuid,
  p_source_shard_id text,
  p_event_type text,
  p_domain text,
  p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, extensions'
SET lock_timeout = '1500ms'
SET statement_timeout = '10s'
AS $function$
DECLARE
  v_domain text;
  v_idempotency_key text;
  v_payload_sha256 text;
  v_existing public.scraper_cluster_inbox%ROWTYPE;
  v_inserted integer := 0;
BEGIN
  IF p_event_id IS NULL OR p_source_shard_id IS NULL OR p_event_type IS NULL
     OR p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'invalid_cluster_inbox_event';
  END IF;
  IF p_event_type NOT IN (
    'catalog.discovered',
    'catalog.category_page.completed',
    'product.extraction.completed',
    'product.extraction.failed',
    'product.enrichment.completed',
    'strategy.observed',
    'worker.metrics'
  ) THEN
    RAISE EXCEPTION 'unsupported_cluster_inbox_event_type';
  END IF;

  v_domain := lower(regexp_replace(btrim(coalesce(p_domain,'')),'^www[.]','','i'));
  IF v_domain = '' OR v_domain !~ '^[a-z0-9][a-z0-9.-]*[.][a-z]{2,}$' THEN
    RAISE EXCEPTION 'invalid_cluster_inbox_domain';
  END IF;

  v_idempotency_key := coalesce(nullif(btrim(p_payload->>'idempotency_key'),''),p_event_id::text);
  IF length(v_idempotency_key) > 240 THEN
    RAISE EXCEPTION 'cluster_inbox_idempotency_key_too_long';
  END IF;

  IF p_event_type IN ('product.extraction.completed','product.extraction.failed') THEN
    IF p_payload->>'schema_version' IS DISTINCT FROM '1'
       OR nullif(p_payload->>'idempotency_key','') IS NULL THEN
      RAISE EXCEPTION 'product_extraction_result_schema_v1_required';
    END IF;
  END IF;

  v_payload_sha256 := encode(extensions.digest(convert_to(p_payload::text,'UTF8'),'sha256'),'hex');

  INSERT INTO public.scraper_cluster_inbox(
    event_id,source_shard_id,event_type,domain,payload,received_at,
    idempotency_key,payload_sha256,materialization_status,
    materialization_attempts,materialization_max_attempts,materialization_available_at
  ) VALUES (
    p_event_id,p_source_shard_id,p_event_type,v_domain,p_payload,now(),
    v_idempotency_key,v_payload_sha256,'pending',0,8,now()
  )
  ON CONFLICT DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;

  SELECT * INTO v_existing
  FROM public.scraper_cluster_inbox
  WHERE event_id=p_event_id;

  IF NOT FOUND THEN
    SELECT * INTO v_existing
    FROM public.scraper_cluster_inbox
    WHERE source_shard_id=p_source_shard_id
      AND event_type=p_event_type
      AND idempotency_key=v_idempotency_key;
  END IF;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'cluster_inbox_acceptance_state_missing';
  END IF;

  IF v_existing.source_shard_id <> p_source_shard_id
     OR v_existing.event_type <> p_event_type
     OR v_existing.domain <> v_domain
     OR v_existing.idempotency_key <> v_idempotency_key
     OR v_existing.payload_sha256 <> v_payload_sha256 THEN
    RETURN jsonb_build_object(
      'accepted',false,
      'status','idempotency_conflict',
      'event_id',v_existing.event_id,
      'idempotency_key',v_idempotency_key
    );
  END IF;

  RETURN jsonb_build_object(
    'accepted',true,
    'status',CASE WHEN v_inserted > 0 THEN 'accepted' ELSE 'duplicate' END,
    'event_id',v_existing.event_id,
    'idempotency_key',v_existing.idempotency_key,
    'payload_sha256',v_existing.payload_sha256
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.claim_scraper_cluster_inbox_events(
  p_limit integer DEFAULT 20,
  p_lease_seconds integer DEFAULT 60
)
RETURNS SETOF public.scraper_cluster_inbox
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public'
SET lock_timeout = '1500ms'
SET statement_timeout = '10s'
AS $function$
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100
     OR p_lease_seconds IS NULL OR p_lease_seconds < 5 OR p_lease_seconds > 600 THEN
    RAISE EXCEPTION 'invalid_cluster_inbox_claim_bounds';
  END IF;

  RETURN QUERY
  WITH candidates AS (
    SELECT i.event_id
    FROM public.scraper_cluster_inbox i
    WHERE i.event_type IN ('product.extraction.completed','product.extraction.failed')
      AND i.materialization_available_at <= now()
      AND i.materialization_attempts < i.materialization_max_attempts
      AND (
        i.materialization_status IN ('pending','retry')
        OR (
          i.materialization_status='processing'
          AND i.materialization_lease_until <= now()
        )
      )
    ORDER BY i.received_at,i.event_id
    FOR UPDATE SKIP LOCKED
    LIMIT p_limit
  )
  UPDATE public.scraper_cluster_inbox i
  SET materialization_status='processing',
      materialization_attempts=i.materialization_attempts+1,
      materialization_lease_token=gen_random_uuid(),
      materialization_lease_until=now()+make_interval(secs=>p_lease_seconds),
      materialization_error=NULL
  FROM candidates c
  WHERE i.event_id=c.event_id
  RETURNING i.*;
END;
$function$;

CREATE OR REPLACE FUNCTION public.release_scraper_cluster_inbox_event(
  p_event_id uuid,
  p_lease_token uuid,
  p_error text,
  p_retry_seconds integer DEFAULT 30
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public'
SET lock_timeout = '1500ms'
SET statement_timeout = '5s'
AS $function$
DECLARE
  v_event public.scraper_cluster_inbox%ROWTYPE;
  v_next_status text;
  v_delay integer;
BEGIN
  SELECT * INTO v_event
  FROM public.scraper_cluster_inbox
  WHERE event_id=p_event_id
  FOR UPDATE;

  IF NOT FOUND OR v_event.materialization_status <> 'processing'
     OR v_event.materialization_lease_token IS DISTINCT FROM p_lease_token THEN
    RETURN jsonb_build_object('released',false,'reason','lease_mismatch');
  END IF;

  v_next_status := CASE
    WHEN v_event.materialization_attempts >= v_event.materialization_max_attempts THEN 'dead_letter'
    ELSE 'retry'
  END;
  v_delay := least(greatest(coalesce(p_retry_seconds,30),1),3600);

  UPDATE public.scraper_cluster_inbox
  SET materialization_status=v_next_status,
      materialization_available_at=now()+make_interval(secs=>v_delay),
      materialization_lease_token=NULL,
      materialization_lease_until=NULL,
      materialization_error=left(coalesce(p_error,'materialization_failed'),2000),
      processing_error=left(coalesce(p_error,'materialization_failed'),2000)
  WHERE event_id=p_event_id;

  RETURN jsonb_build_object('released',true,'status',v_next_status,'retry_in_seconds',v_delay);
END;
$function$;

CREATE OR REPLACE FUNCTION public.materialize_scraper_cluster_inbox_event(
  p_event_id uuid,
  p_lease_token uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, extensions'
SET lock_timeout = '2s'
SET statement_timeout = '15s'
AS $function$
DECLARE
  v_event public.scraper_cluster_inbox%ROWTYPE;
  v_receipt public.scraper_cluster_result_receipts%ROWTYPE;
  v_route public.scraper_cluster_domain_routes%ROWTYPE;
  v_queue public.product_extraction_queue%ROWTYPE;
  v_payload jsonb;
  v_extraction jsonb;
  v_product_row jsonb;
  v_columns text;
  v_select_columns text;
  v_update_columns text;
  v_missing_required text;
  v_task_id uuid;
  v_attempt integer;
  v_url text;
  v_domain text;
  v_result_key text;
  v_status text;
  v_retry_seconds integer;
  v_digest text;
  v_outcome jsonb;
BEGIN
  SELECT * INTO v_event
  FROM public.scraper_cluster_inbox
  WHERE event_id=p_event_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('materialized',false,'reason','event_not_found');
  END IF;

  IF v_event.materialization_status='materialized' THEN
    RETURN jsonb_build_object('materialized',true,'duplicate',true,'event_id',p_event_id);
  END IF;

  IF v_event.materialization_status <> 'processing'
     OR v_event.materialization_lease_token IS DISTINCT FROM p_lease_token
     OR v_event.materialization_lease_until < now() THEN
    RETURN jsonb_build_object('materialized',false,'reason','lease_mismatch_or_expired');
  END IF;

  v_digest := encode(extensions.digest(convert_to(v_event.payload::text,'UTF8'),'sha256'),'hex');
  IF v_digest <> v_event.payload_sha256 THEN
    RAISE EXCEPTION 'cluster_inbox_payload_digest_mismatch';
  END IF;

  IF v_event.event_type NOT IN ('product.extraction.completed','product.extraction.failed') THEN
    RAISE EXCEPTION 'unsupported_cluster_result_materializer_event';
  END IF;

  SELECT * INTO v_route
  FROM public.scraper_cluster_domain_routes
  WHERE domain=v_event.domain
  FOR SHARE;

  IF NOT FOUND OR v_route.status <> 'active'
     OR v_route.shard_id <> v_event.source_shard_id THEN
    RAISE EXCEPTION 'cluster_result_domain_owner_mismatch';
  END IF;

  v_payload := v_event.payload;
  IF v_payload->>'schema_version' IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'unsupported_product_result_schema_version';
  END IF;

  v_task_id := nullif(v_payload->>'task_id','')::uuid;
  v_attempt := nullif(v_payload->>'task_attempt','')::integer;
  v_url := nullif(v_payload->>'url','');
  v_result_key := nullif(v_payload->>'idempotency_key','');

  IF v_task_id IS NULL OR v_attempt IS NULL OR v_attempt < 1
     OR v_url IS NULL OR v_result_key IS NULL
     OR v_result_key <> 'product-extraction:'||v_task_id::text||':'||v_attempt::text
     OR public.product_extraction_queue_domain(v_url) <> v_event.domain THEN
    RAISE EXCEPTION 'invalid_product_extraction_task_envelope';
  END IF;

  SELECT * INTO v_receipt
  FROM public.scraper_cluster_result_receipts
  WHERE source_shard_id=v_event.source_shard_id
    AND event_type=v_event.event_type
    AND idempotency_key=v_result_key;

  IF FOUND THEN
    IF v_receipt.payload_sha256 <> v_digest THEN
      RAISE EXCEPTION 'product_result_idempotency_payload_conflict';
    END IF;
    UPDATE public.scraper_cluster_inbox
    SET materialization_status='materialized',
        materialized_at=now(),
        processed_at=coalesce(processed_at,now()),
        materialization_lease_token=NULL,
        materialization_lease_until=NULL,
        processing_error=NULL,
        materialization_error=NULL
    WHERE event_id=p_event_id;
    RETURN jsonb_build_object('materialized',true,'duplicate',true,'event_id',p_event_id,'result_key',v_result_key);
  END IF;

  SELECT * INTO v_queue
  FROM public.product_extraction_queue
  WHERE id=v_task_id
  FOR UPDATE;

  IF NOT FOUND OR v_queue.url <> v_url
     OR v_queue.status NOT IN ('pending','processing')
     OR v_queue.attempts + 1 <> v_attempt THEN
    RAISE EXCEPTION 'product_extraction_queue_attempt_or_url_mismatch';
  END IF;

  IF v_event.event_type='product.extraction.completed' THEN
    v_extraction := v_payload->'extraction';
    IF v_extraction IS NULL OR jsonb_typeof(v_extraction) <> 'object' THEN
      RAISE EXCEPTION 'product_extraction_payload_required';
    END IF;

    v_status := v_extraction->>'status';
    IF v_status NOT IN ('complete','partial') THEN
      RAISE EXCEPTION 'invalid_product_extraction_status';
    END IF;
    IF nullif(v_extraction->>'confidence','') IS NULL
       OR (v_extraction->>'confidence')::numeric < 0
       OR (v_extraction->>'confidence')::numeric > 1 THEN
      RAISE EXCEPTION 'invalid_product_extraction_confidence';
    END IF;

    IF v_extraction ?| ARRAY[
      'url','domain','global_product_id','identity_candidate_id',
      'identity_status','identity_confidence','ean_verified'
    ] THEN
      RAISE EXCEPTION 'worker_result_contains_coordinator_owned_fields';
    END IF;

    v_product_row := jsonb_build_object(
      'id',gen_random_uuid(),
      'url',v_url,
      'domain',v_event.domain,
      'platform',v_extraction->'platform',
      'ean',v_extraction->'ean',
      -- Checksum validity is not product-to-GTIN identity verification.
      'ean_verified',false,
      'name',v_extraction->'name',
      'brand',v_extraction->'brand',
      'category',v_extraction->'category',
      'subcategory',v_extraction->'subcategory',
      'image_url',v_extraction->'image_url',
      'price',v_extraction->'price',
      'currency',v_extraction->'currency',
      'status',v_status,
      'confidence',(v_extraction->>'confidence')::numeric,
      'evidence',coalesce(v_extraction->'evidence','{}'::jsonb) ||
        jsonb_build_object('_distributed_result',jsonb_build_object(
          'source_shard_id',v_event.source_shard_id,
          'event_id',p_event_id,
          'result_key',v_result_key,
          'schema_version',1,
          'ean_checksum_valid_claim',v_extraction->'ean_checksum_valid'
        )),
      'ai_used',coalesce((v_extraction->>'ai_used')::boolean,false),
      'ai_model',v_extraction->'ai_model',
      'ai_input_tokens',greatest(coalesce((v_extraction->>'ai_input_tokens')::integer,0),0),
      'ai_output_tokens',greatest(coalesce((v_extraction->>'ai_output_tokens')::integer,0),0),
      'last_error',null,
      'fetched_at',coalesce(nullif(v_extraction->>'fetched_at','')::timestamptz,now()),
      'created_at',now(),
      'updated_at',now(),
      'identity_status','unmatched',
      'identity_confidence',0,
      'price_observed_at',CASE WHEN nullif(v_extraction->>'price','') IS NULL THEN NULL
        ELSE coalesce(nullif(v_extraction->>'fetched_at','')::timestamptz,now()) END,
      'price_observation_status',CASE WHEN nullif(v_extraction->>'price','') IS NULL THEN 'missing' ELSE 'observed' END
    );

    -- Fail closed if the live table has gained a required column which the
    -- versioned worker-result contract does not provide.
    SELECT string_agg(a.attname,', ' ORDER BY a.attnum)
    INTO v_missing_required
    FROM pg_attribute a
    LEFT JOIN pg_attrdef d ON d.adrelid=a.attrelid AND d.adnum=a.attnum
    WHERE a.attrelid='public.product_extractions'::regclass
      AND a.attnum>0 AND NOT a.attisdropped
      AND a.attnotnull AND d.oid IS NULL
      AND a.attgenerated=''
      AND NOT (v_product_row ? a.attname);

    IF v_missing_required IS NOT NULL THEN
      RAISE EXCEPTION 'product_extractions_required_mapping_missing:%',v_missing_required;
    END IF;

    -- Include url/domain in the INSERT so required columns are populated,
    -- but keep them immutable on conflict. Coordinator identity fields and the
    -- generated id/created_at remain centrally owned as well.
    SELECT
      string_agg(format('%I',a.attname),', ' ORDER BY a.attnum)
        FILTER (WHERE a.attname NOT IN (
          'id','created_at','ean_verified',
          'global_product_id','identity_candidate_id','identity_status','identity_confidence'
        )),
      string_agg(format('r.%I',a.attname),', ' ORDER BY a.attnum)
        FILTER (WHERE a.attname NOT IN (
          'id','created_at','ean_verified',
          'global_product_id','identity_candidate_id','identity_status','identity_confidence'
        )),
      string_agg(format('%1$I=EXCLUDED.%1$I',a.attname),', ' ORDER BY a.attnum)
        FILTER (WHERE a.attname NOT IN (
          'id','url','domain','created_at','ean_verified',
          'global_product_id','identity_candidate_id','identity_status','identity_confidence'
        ))
    INTO v_columns,v_select_columns,v_update_columns
    FROM pg_attribute a
    WHERE a.attrelid='public.product_extractions'::regclass
      AND a.attnum>0 AND NOT a.attisdropped
      AND a.attgenerated=''
      AND v_product_row ? a.attname;

    IF v_columns IS NULL OR v_update_columns IS NULL THEN
      RAISE EXCEPTION 'product_extractions_materialization_mapping_empty';
    END IF;

    EXECUTE format(
      'INSERT INTO public.product_extractions (%1$s) '||
      'SELECT %2$s FROM jsonb_populate_record(NULL::public.product_extractions,$1) r '||
      'ON CONFLICT (url) DO UPDATE SET %3$s, '||
      'ean_verified=CASE WHEN public.product_extractions.ean IS DISTINCT FROM EXCLUDED.ean '||
      'THEN false ELSE public.product_extractions.ean_verified END '||
      'WHERE EXCLUDED.fetched_at >= public.product_extractions.fetched_at',
      v_columns,v_select_columns,v_update_columns
    ) USING v_product_row;

    UPDATE public.product_extraction_queue
    SET attempts=v_attempt,status='completed',locked_at=NULL,last_error=NULL,
        next_attempt_at=now(),updated_at=now()
    WHERE id=v_task_id;

    v_outcome := jsonb_build_object(
      'status','materialized',
      'product_url',v_url,
      'extraction_status',v_status,
      'ean_verified',false
    );
  ELSE
    v_retry_seconds := least(greatest(coalesce((v_payload->>'retry_after_seconds')::integer,300),1),86400);
    v_status := CASE WHEN v_attempt >= v_queue.max_attempts THEN 'failed' ELSE 'pending' END;

    IF jsonb_typeof(v_payload->'error') <> 'object' THEN
      RAISE EXCEPTION 'product_extraction_failure_error_object_required';
    END IF;

    UPDATE public.product_extraction_queue
    SET attempts=v_attempt,status=v_status,locked_at=NULL,
        last_error=left(coalesce(v_payload->'error'->>'message','worker_extraction_failed'),2000),
        next_attempt_at=CASE WHEN v_status='pending' THEN now()+make_interval(secs=>v_retry_seconds) ELSE now() END,
        updated_at=now()
    WHERE id=v_task_id;

    v_outcome := jsonb_build_object(
      'status',v_status,
      'product_url',v_url,
      'attempt',v_attempt,
      'retry_after_seconds',CASE WHEN v_status='pending' THEN v_retry_seconds ELSE 0 END,
      'error_code',left(coalesce(v_payload->'error'->>'code','worker_extraction_failed'),120)
    );
  END IF;

  INSERT INTO public.scraper_cluster_result_receipts(
    event_id,source_shard_id,event_type,idempotency_key,payload_sha256,outcome,materialized_at
  ) VALUES (
    p_event_id,v_event.source_shard_id,v_event.event_type,v_result_key,v_digest,v_outcome,now()
  );

  UPDATE public.scraper_cluster_inbox
  SET materialization_status='materialized',
      materialized_at=now(),
      processed_at=coalesce(processed_at,now()),
      materialization_lease_token=NULL,
      materialization_lease_until=NULL,
      processing_error=NULL,
      materialization_error=NULL
  WHERE event_id=p_event_id;

  RETURN jsonb_build_object(
    'materialized',true,
    'duplicate',false,
    'event_id',p_event_id,
    'result_key',v_result_key,
    'outcome',v_outcome
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.accept_scraper_cluster_inbox_event(uuid,text,text,text,jsonb)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_scraper_cluster_inbox_events(integer,integer)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.release_scraper_cluster_inbox_event(uuid,uuid,text,integer)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.materialize_scraper_cluster_inbox_event(uuid,uuid)
  FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.accept_scraper_cluster_inbox_event(uuid,text,text,text,jsonb)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_scraper_cluster_inbox_events(integer,integer)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.release_scraper_cluster_inbox_event(uuid,uuid,text,integer)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.materialize_scraper_cluster_inbox_event(uuid,uuid)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
