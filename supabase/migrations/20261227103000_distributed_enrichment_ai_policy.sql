-- Fail-closed AI-input policy propagation for distributed product enrichment.
-- A worker excerpt is eligible for Gemini only when the originating extraction
-- persisted an explicit robots content-signal permission.
SET lock_timeout='1500ms';
SET statement_timeout='30s';

ALTER TABLE public.product_enrichment_queue
  ADD COLUMN IF NOT EXISTS ai_input_allowed boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.materialize_scraper_cluster_inbox_event(p_event_id uuid, p_lease_token uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog, public, extensions'
 SET lock_timeout TO '2s'
 SET statement_timeout TO '15s'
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
  v_enrichment jsonb;
  v_missing_fields jsonb := '[]'::jsonb;
  v_page_excerpt text;
  v_ai_input_allowed boolean := false;
  v_enrichment_queued integer := 0;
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

    -- Distributed workers collect page evidence but do not hold Gemini credentials.
    -- Route partial results to the coordinator's existing enrichment queue.
    v_enrichment := v_payload->'enrichment';
    IF v_status='partial' AND v_enrichment IS NOT NULL
       AND jsonb_typeof(v_enrichment) <> 'null'::text THEN
      IF jsonb_typeof(v_enrichment) <> 'object'
         OR jsonb_typeof(v_enrichment->'page_excerpt') IS DISTINCT FROM 'string'
         OR jsonb_typeof(v_enrichment->'missing_fields') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'invalid_product_enrichment_handoff_payload';
      END IF;

      v_page_excerpt := left(coalesce(v_enrichment->>'page_excerpt',''),7000);
      -- Missing or malformed policy provenance is fail-closed: never send this excerpt to Gemini.
      v_ai_input_allowed := (v_extraction->'evidence'->'_content_policy'->>'ai_input_allowed') = 'true';
      SELECT coalesce(jsonb_agg(to_jsonb(field) ORDER BY field),'[]'::jsonb)
      INTO v_missing_fields
      FROM (
        SELECT DISTINCT item.field AS field
        FROM jsonb_array_elements_text(v_enrichment->'missing_fields') AS item(field)
        WHERE item.field = ANY(ARRAY['ean','name','brand','category','subcategory']::text[])
          AND nullif(btrim(coalesce(v_extraction->>item.field,'')),'') IS NULL
      ) missing;

      IF v_page_excerpt <> '' AND jsonb_array_length(v_missing_fields) > 0 THEN
        INSERT INTO public.product_enrichment_queue(
          url,domain,page_excerpt,missing_fields,ai_input_allowed,status,attempts,max_attempts,
          next_attempt_at,locked_at,last_error,updated_at
        ) VALUES (
          v_url,v_event.domain,v_page_excerpt,v_missing_fields,v_ai_input_allowed,'pending',0,8,
          now(),NULL,NULL,now()
        )
        ON CONFLICT (url) DO UPDATE SET
          domain=EXCLUDED.domain,
          page_excerpt=EXCLUDED.page_excerpt,
          missing_fields=EXCLUDED.missing_fields,
          ai_input_allowed=EXCLUDED.ai_input_allowed,
          status=CASE
            WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN 'pending'
            ELSE public.product_enrichment_queue.status
          END,
          attempts=CASE
            WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN 0
            ELSE public.product_enrichment_queue.attempts
          END,
          next_attempt_at=CASE
            WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN now()
            ELSE public.product_enrichment_queue.next_attempt_at
          END,
          locked_at=CASE
            WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN NULL
            ELSE public.product_enrichment_queue.locked_at
          END,
          last_error=CASE
            WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN NULL
            ELSE public.product_enrichment_queue.last_error
          END,
          updated_at=now()
        WHERE public.product_enrichment_queue.status <> 'processing';
        GET DIAGNOSTICS v_enrichment_queued = ROW_COUNT;
      END IF;
    END IF;

    v_outcome := jsonb_build_object(
      'status','materialized',
      'product_url',v_url,
      'extraction_status',v_status,
      'ean_verified',false,
      'enrichment_queued',v_enrichment_queued > 0,
      'enrichment_missing_fields',v_missing_fields
    );
  ELSE
    v_retry_seconds := least(greatest(coalesce((v_payload->>'retry_after_seconds')::integer,300),1),86400);
    v_status := CASE WHEN coalesce((v_payload->'error'->>'terminal')::boolean,false) OR v_attempt >= v_queue.max_attempts THEN 'failed' ELSE 'pending' END;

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

RESET lock_timeout;
RESET statement_timeout;
