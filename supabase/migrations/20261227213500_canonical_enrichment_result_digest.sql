-- Canonical digest for owner enrichment results across JSON transports.
SET lock_timeout='1500ms';
SET statement_timeout='10s';

CREATE OR REPLACE FUNCTION public.publish_scraper_cluster_enrichment_handoff_results(p_url text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog','public','extensions'
SET lock_timeout = '1500ms'
SET statement_timeout = '10s'
AS $function$
DECLARE
  v_product public.product_extractions%ROWTYPE;
  v_queue public.product_enrichment_queue%ROWTYPE;
  v_handoff public.scraper_cluster_enrichment_handoffs%ROWTYPE;
  v_fields jsonb;
  v_field_evidence jsonb;
  v_remaining jsonb;
  v_payload jsonb;
  v_digest text;
  v_key text;
  v_event_id uuid;
  v_queued integer := 0;
BEGIN
  SELECT * INTO v_product
  FROM public.product_extractions
  WHERE url=p_url;
  IF NOT FOUND THEN RETURN 0; END IF;

  SELECT * INTO v_queue
  FROM public.product_enrichment_queue
  WHERE url=p_url;

  FOR v_handoff IN
    SELECT *
    FROM public.scraper_cluster_enrichment_handoffs
    WHERE url=p_url AND status='awaiting_enrichment'
    ORDER BY created_at,handoff_id
    FOR UPDATE
  LOOP
    v_fields := jsonb_build_object(
      'ean',v_product.ean,
      'name',v_product.name,
      'brand',v_product.brand,
      'category',v_product.category,
      'subcategory',v_product.subcategory
    );
    v_field_evidence := jsonb_build_object(
      'ean',v_product.evidence->'ean',
      'name',v_product.evidence->'name',
      'brand',v_product.evidence->'brand',
      'category',v_product.evidence->'category',
      'subcategory',v_product.evidence->'subcategory'
    );
    SELECT coalesce(jsonb_agg(to_jsonb(field) ORDER BY field),'[]'::jsonb)
    INTO v_remaining
    FROM (
      SELECT field
      FROM (VALUES
        ('ean',v_product.ean),
        ('name',v_product.name),
        ('brand',v_product.brand),
        ('category',v_product.category),
        ('subcategory',v_product.subcategory)
      ) AS required(field,value)
      WHERE nullif(btrim(value),'') IS NULL
    ) missing;

    v_key := 'product-enrichment-result:'||v_handoff.source_shard_id||':'||v_handoff.source_queue_id::text;
    v_payload := jsonb_build_object(
      'schema_version',1,
      'source_shard_id',v_handoff.source_shard_id,
      'source_queue_id',v_handoff.source_queue_id,
      'source_queue_attempt',v_handoff.source_queue_attempt,
      'url',v_handoff.url,
      'domain',v_handoff.domain,
      'idempotency_key',v_key,
      'result_status',CASE WHEN coalesce(v_queue.status,'completed')='failed' THEN 'failed' ELSE 'completed' END,
      'requested_fields',v_handoff.requested_fields,
      'ai_input_allowed',v_handoff.ai_input_allowed,
      'fields',v_fields,
      'field_evidence',v_field_evidence,
      'remaining_fields',v_remaining,
      'ean_verified',coalesce(v_product.ean_verified,false),
      'confidence',coalesce(v_product.confidence,0),
      'ai_used',coalesce(v_product.ai_used,false),
      'ai_model',v_product.ai_model,
      'ai_input_tokens',coalesce(v_product.ai_input_tokens,0),
      'ai_output_tokens',coalesce(v_product.ai_output_tokens,0),
      'last_error',coalesce(v_queue.last_error,v_product.last_error),
      'source_updated_at',v_product.updated_at
    );
    -- Canonicalize numeric(5,4) confidence before hashing so JSON transports
    -- that serialize 0.9800 as 0.98 produce the same digest on the owner worker.
    v_digest := encode(extensions.digest(convert_to(
      jsonb_set(v_payload,'{confidence}',
        to_jsonb((v_payload->>'confidence')::numeric(5,4)),true)::text,
      'UTF8'),'sha256'),'hex');
    v_payload := v_payload || jsonb_build_object('result_sha256',v_digest);

    INSERT INTO public.scraper_cluster_outbox(
      idempotency_key,target_shard_id,event_type,domain,payload,status,attempt_count,
      max_attempts,available_at,created_at,updated_at
    ) VALUES (
      v_key,v_handoff.source_shard_id,'product.enrichment.apply',v_handoff.domain,
      v_payload,'pending',0,12,now(),now(),now()
    )
    ON CONFLICT (idempotency_key) DO NOTHING
    RETURNING event_id INTO v_event_id;

    IF v_event_id IS NULL THEN
      SELECT event_id,payload INTO v_event_id,v_payload
      FROM public.scraper_cluster_outbox
      WHERE idempotency_key=v_key;
      IF v_event_id IS NULL
         OR v_payload->>'result_sha256' IS DISTINCT FROM v_digest THEN
        RAISE EXCEPTION 'enrichment_result_idempotency_conflict';
      END IF;
    END IF;

    UPDATE public.scraper_cluster_enrichment_handoffs
    SET status='result_queued',result_event_id=v_event_id,
        result_sha256=v_digest,updated_at=now()
    WHERE handoff_id=v_handoff.handoff_id;
    v_queued := v_queued + 1;
  END LOOP;
  RETURN v_queued;
END;
$function$;

RESET lock_timeout;
RESET statement_timeout;
