-- Owner-aware enrichment handoff for legacy worker-local queue rows.
-- The coordinator owns Gemini spend; the source shard keeps product write ownership.
SET lock_timeout = '1500ms';
SET statement_timeout = '30s';

ALTER TABLE public.product_enrichment_queue
  ADD COLUMN IF NOT EXISTS ai_input_allowed boolean NOT NULL DEFAULT false;

-- Preserve prior permission only when the extraction stored explicit policy evidence.
-- Missing/unknown policy stays denied.
UPDATE public.product_enrichment_queue q
SET ai_input_allowed = coalesce((p.evidence->'_content_policy'->>'ai_input_allowed') = 'true',false)
FROM public.product_extractions p
WHERE p.url=q.url
  AND q.ai_input_allowed IS DISTINCT FROM
    coalesce((p.evidence->'_content_policy'->>'ai_input_allowed') = 'true',false);

CREATE TABLE IF NOT EXISTS public.scraper_cluster_enrichment_handoffs (
  handoff_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  source_shard_id text NOT NULL REFERENCES public.scraper_cluster_shards(shard_id) ON DELETE RESTRICT,
  source_queue_id uuid NOT NULL,
  source_queue_attempt integer NOT NULL CHECK (source_queue_attempt >= 1),
  url text NOT NULL,
  domain text NOT NULL,
  request_idempotency_key text NOT NULL,
  request_sha256 text NOT NULL CHECK (request_sha256 ~ '^[0-9a-f]{64}$'),
  requested_fields jsonb NOT NULL CHECK (jsonb_typeof(requested_fields)='array'),
  ai_input_allowed boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'awaiting_enrichment'
    CHECK (status IN ('awaiting_enrichment','result_queued','acknowledged','stale','failed')),
  result_event_id uuid,
  result_sha256 text CHECK (result_sha256 IS NULL OR result_sha256 ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(source_shard_id,source_queue_id),
  UNIQUE(request_idempotency_key)
);

CREATE INDEX IF NOT EXISTS scraper_cluster_enrichment_handoffs_url_idx
  ON public.scraper_cluster_enrichment_handoffs(url,status);

ALTER TABLE public.scraper_cluster_enrichment_handoffs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.scraper_cluster_enrichment_handoffs FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.scraper_cluster_enrichment_handoffs TO service_role;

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

CREATE OR REPLACE FUNCTION public.accept_scraper_cluster_enrichment_handoff(
  p_source_shard_id text,
  p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog','public','extensions'
SET lock_timeout = '1500ms'
SET statement_timeout = '10s'
AS $function$
DECLARE
  v_queue_id uuid;
  v_attempt integer;
  v_url text;
  v_domain text;
  v_key text;
  v_excerpt text;
  v_ai_input_allowed boolean;
  v_requested jsonb;
  v_missing jsonb;
  v_digest text;
  v_route public.scraper_cluster_domain_routes%ROWTYPE;
  v_product public.product_extractions%ROWTYPE;
  v_queue public.product_enrichment_queue%ROWTYPE;
  v_handoff public.scraper_cluster_enrichment_handoffs%ROWTYPE;
  v_inserted integer := 0;
  v_status text;
  v_result_count integer := 0;
BEGIN
  IF p_source_shard_id IS NULL OR length(p_source_shard_id)<2
     OR p_payload IS NULL OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR p_payload->>'schema_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(p_payload->'ai_input_allowed') IS DISTINCT FROM 'boolean' THEN
    RAISE EXCEPTION 'invalid_enrichment_handoff_request';
  END IF;

  v_queue_id := nullif(p_payload->>'source_queue_id','')::uuid;
  v_attempt := nullif(p_payload->>'source_queue_attempt','')::integer;
  v_url := nullif(btrim(p_payload->>'url'),'');
  v_domain := lower(regexp_replace(btrim(coalesce(p_payload->>'domain','')),'^www[.]','','i'));
  v_excerpt := left(coalesce(p_payload->>'page_excerpt',''),7000);
  v_ai_input_allowed := (p_payload->>'ai_input_allowed')::boolean;
  v_key := 'product-enrichment-request:'||p_source_shard_id||':'||coalesce(v_queue_id::text,'');
  IF v_queue_id IS NULL OR v_attempt IS NULL OR v_attempt<1
     OR v_url IS NULL OR length(v_url)>2048 OR v_domain=''
     OR public.product_extraction_queue_domain(v_url) IS DISTINCT FROM v_domain
     OR jsonb_typeof(p_payload->'missing_fields') IS DISTINCT FROM 'array'
     OR v_excerpt='' THEN
    RAISE EXCEPTION 'invalid_enrichment_handoff_identity_or_evidence';
  END IF;
  IF p_payload->>'idempotency_key' IS DISTINCT FROM v_key THEN
    RAISE EXCEPTION 'enrichment_handoff_idempotency_key_invalid';
  END IF;

  SELECT * INTO v_route
  FROM public.scraper_cluster_domain_routes
  WHERE domain=v_domain
  FOR SHARE;
  IF NOT FOUND OR v_route.status<>'active' OR v_route.shard_id<>p_source_shard_id THEN
    RAISE EXCEPTION 'enrichment_handoff_domain_owner_mismatch';
  END IF;

  SELECT * INTO v_product
  FROM public.product_extractions
  WHERE url=v_url
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'enrichment_handoff_central_product_missing'; END IF;
  IF lower(regexp_replace(v_product.domain,'^www[.]','','i'))<>v_domain THEN
    RAISE EXCEPTION 'enrichment_handoff_product_domain_mismatch';
  END IF;

  SELECT coalesce(jsonb_agg(to_jsonb(field) ORDER BY field),'[]'::jsonb)
  INTO v_requested
  FROM (
    SELECT DISTINCT item.field AS field
    FROM jsonb_array_elements_text(p_payload->'missing_fields') AS item(field)
    WHERE item.field=ANY(ARRAY['ean','name','brand','category','subcategory']::text[])
  ) requested;
  IF jsonb_array_length(v_requested)=0 THEN
    RAISE EXCEPTION 'enrichment_handoff_has_no_supported_fields';
  END IF;

  SELECT coalesce(jsonb_agg(to_jsonb(field) ORDER BY field),'[]'::jsonb)
  INTO v_missing
  FROM (
    SELECT requested.field
    FROM jsonb_array_elements_text(v_requested) AS requested(field)
    WHERE CASE requested.field
      WHEN 'ean' THEN nullif(btrim(v_product.ean),'') IS NULL
      WHEN 'name' THEN nullif(btrim(v_product.name),'') IS NULL
      WHEN 'brand' THEN nullif(btrim(v_product.brand),'') IS NULL
      WHEN 'category' THEN nullif(btrim(v_product.category),'') IS NULL
      WHEN 'subcategory' THEN nullif(btrim(v_product.subcategory),'') IS NULL
      ELSE false
    END
  ) missing;

  v_digest := encode(extensions.digest(convert_to(jsonb_build_object(
    'source_shard_id',p_source_shard_id,
    'source_queue_id',v_queue_id,
    'url',v_url,'domain',v_domain,
    'requested_fields',v_requested,
    'page_excerpt',v_excerpt
  )::text,'UTF8'),'sha256'),'hex');

  INSERT INTO public.scraper_cluster_enrichment_handoffs(
    source_shard_id,source_queue_id,source_queue_attempt,url,domain,
    request_idempotency_key,request_sha256,requested_fields,ai_input_allowed,status
  ) VALUES (
    p_source_shard_id,v_queue_id,v_attempt,v_url,v_domain,
    v_key,v_digest,v_requested,v_ai_input_allowed,'awaiting_enrichment'
  )
  ON CONFLICT (source_shard_id,source_queue_id) DO NOTHING;
  GET DIAGNOSTICS v_inserted=ROW_COUNT;

  SELECT * INTO v_handoff
  FROM public.scraper_cluster_enrichment_handoffs
  WHERE source_shard_id=p_source_shard_id AND source_queue_id=v_queue_id
  FOR UPDATE;
  IF NOT FOUND OR v_handoff.request_idempotency_key<>v_key
     OR v_handoff.request_sha256<>v_digest OR v_handoff.url<>v_url THEN
    RAISE EXCEPTION 'enrichment_handoff_replay_payload_conflict';
  END IF;

  -- Robots permission is mutable policy, not request identity. A retry can only
  -- preserve or downgrade permission while the handoff is still awaiting work.
  IF v_handoff.status='awaiting_enrichment' THEN
    UPDATE public.scraper_cluster_enrichment_handoffs
    SET ai_input_allowed=ai_input_allowed AND v_ai_input_allowed,updated_at=now()
    WHERE handoff_id=v_handoff.handoff_id
    RETURNING * INTO v_handoff;
    -- The handoff stores a monotonic permission decision. Retries must use
    -- that effective value, never the incoming request value, to update queue state.
    v_ai_input_allowed := v_handoff.ai_input_allowed;
  END IF;

  IF v_handoff.status='awaiting_enrichment' THEN
    IF jsonb_array_length(v_missing)>0 THEN
      INSERT INTO public.product_enrichment_queue(
        url,domain,page_excerpt,missing_fields,ai_input_allowed,status,attempts,max_attempts,
        next_attempt_at,locked_at,last_error,created_at,updated_at
      ) VALUES (
        v_url,v_domain,v_excerpt,v_missing,v_ai_input_allowed,'pending',0,8,now(),NULL,NULL,now(),now()
      )
      ON CONFLICT (url) DO UPDATE SET
        domain=EXCLUDED.domain,
        page_excerpt=EXCLUDED.page_excerpt,
        missing_fields=EXCLUDED.missing_fields,
        ai_input_allowed=EXCLUDED.ai_input_allowed,
        status=CASE WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN 'pending'
                    ELSE public.product_enrichment_queue.status END,
        attempts=CASE WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN 0
                      ELSE public.product_enrichment_queue.attempts END,
        next_attempt_at=CASE WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN now()
                             ELSE public.product_enrichment_queue.next_attempt_at END,
        locked_at=CASE WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN NULL
                       ELSE public.product_enrichment_queue.locked_at END,
        last_error=CASE WHEN public.product_enrichment_queue.status IN ('completed','failed') THEN NULL
                        ELSE public.product_enrichment_queue.last_error END,
        updated_at=now()
      WHERE public.product_enrichment_queue.status <> 'processing';

      SELECT * INTO v_queue
      FROM public.product_enrichment_queue
      WHERE url=v_url
      FOR UPDATE;
      IF NOT FOUND THEN RAISE EXCEPTION 'enrichment_handoff_central_queue_missing'; END IF;
      IF v_queue.status='processing' AND NOT v_ai_input_allowed THEN
        RAISE EXCEPTION 'enrichment_queue_already_processing_under_unknown_ai_policy';
      END IF;
      v_status:=v_queue.status;
      IF v_status IN ('completed','failed') THEN
        v_result_count:=public.publish_scraper_cluster_enrichment_handoff_results(v_url);
      END IF;
    ELSE
      v_status:='completed';
      v_result_count:=public.publish_scraper_cluster_enrichment_handoff_results(v_url);
    END IF;
  ELSE
    v_status:=v_handoff.status;
  END IF;

  RETURN jsonb_build_object(
    'accepted',true,
    'duplicate',v_inserted=0,
    'handoff_id',v_handoff.handoff_id,
    'status',v_status,
    'central_missing_fields',v_missing,
    'result_queued',v_result_count>0
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.ack_scraper_cluster_enrichment_handoff(
  p_source_shard_id text,
  p_source_queue_id uuid,
  p_result_sha256 text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog','public'
SET lock_timeout = '1500ms'
SET statement_timeout = '5s'
AS $function$
DECLARE
  v_row public.scraper_cluster_enrichment_handoffs%ROWTYPE;
BEGIN
  SELECT * INTO v_row
  FROM public.scraper_cluster_enrichment_handoffs
  WHERE source_shard_id=p_source_shard_id
    AND source_queue_id=p_source_queue_id
  FOR UPDATE;
  IF NOT FOUND OR v_row.result_sha256 IS DISTINCT FROM p_result_sha256 THEN
    RETURN jsonb_build_object('acknowledged',false,'reason','handoff_or_digest_mismatch');
  END IF;
  IF v_row.status='acknowledged' THEN
    RETURN jsonb_build_object('acknowledged',true,'duplicate',true,'handoff_id',v_row.handoff_id);
  END IF;
  IF v_row.status<>'result_queued' THEN
    RETURN jsonb_build_object('acknowledged',false,'reason','handoff_not_result_queued');
  END IF;
  UPDATE public.scraper_cluster_enrichment_handoffs
  SET status='acknowledged',updated_at=now()
  WHERE handoff_id=v_row.handoff_id;
  RETURN jsonb_build_object('acknowledged',true,'duplicate',false,'handoff_id',v_row.handoff_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.on_product_enrichment_handoff_queue_terminal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog','public'
AS $function$
BEGIN
  IF NEW.status IN ('completed','failed') AND NEW.status IS DISTINCT FROM OLD.status THEN
    PERFORM public.publish_scraper_cluster_enrichment_handoff_results(NEW.url);
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS product_enrichment_handoff_queue_terminal ON public.product_enrichment_queue;
CREATE TRIGGER product_enrichment_handoff_queue_terminal
AFTER UPDATE OF status ON public.product_enrichment_queue
FOR EACH ROW EXECUTE FUNCTION public.on_product_enrichment_handoff_queue_terminal();

-- The existing product command lease remains gated by canary/distributed config.
-- Enrichment apply messages use the same owner route and lease/ack/nack protocol.
CREATE OR REPLACE FUNCTION public.claim_scraper_cluster_outbox(
  p_target_shard_id text,
  p_limit integer DEFAULT 10,
  p_lease_seconds integer DEFAULT 90
)
RETURNS SETOF public.scraper_cluster_outbox
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
SET lock_timeout TO '1500ms'
SET statement_timeout TO '10s'
AS $function$
DECLARE
  v_distributed boolean;
  v_canary boolean;
  v_domains text[];
BEGIN
  IF p_target_shard_id IS NULL OR length(p_target_shard_id)=0 THEN
    RAISE EXCEPTION 'target shard is required';
  END IF;
  SELECT distributed_enabled,canary_enabled,canary_domains
  INTO v_distributed,v_canary,v_domains
  FROM public.scraper_cluster_config WHERE singleton;
  IF coalesce(v_distributed,false) IS NOT TRUE AND coalesce(v_canary,false) IS NOT TRUE THEN
    RETURN;
  END IF;

  UPDATE public.scraper_cluster_outbox
  SET status=CASE WHEN attempt_count>=max_attempts THEN 'dead' ELSE 'pending' END,
      lease_token=NULL,lease_until=NULL,
      last_error=coalesce(last_error,'delivery_lease_expired'),updated_at=clock_timestamp()
  WHERE target_shard_id=p_target_shard_id
    AND event_type IN ('product.extract','product.enrichment.apply')
    AND status='leased' AND lease_until<clock_timestamp()
    AND (v_distributed OR domain=ANY(coalesce(v_domains,'{}'::text[])));

  RETURN QUERY
  WITH picked AS MATERIALIZED (
    SELECT event_id
    FROM public.scraper_cluster_outbox
    WHERE target_shard_id=p_target_shard_id
      AND event_type IN ('product.extract','product.enrichment.apply')
      AND status='pending' AND available_at<=clock_timestamp()
      AND attempt_count<max_attempts
      AND (v_distributed OR domain=ANY(coalesce(v_domains,'{}'::text[])))
    ORDER BY available_at,created_at,event_id
    FOR UPDATE SKIP LOCKED
    LIMIT greatest(1,least(coalesce(p_limit,10),50))
  ),
  claimed AS (
    UPDATE public.scraper_cluster_outbox event
    SET status='leased',attempt_count=event.attempt_count+1,
        lease_token=gen_random_uuid(),
        lease_until=clock_timestamp()+make_interval(secs=>greatest(15,least(coalesce(p_lease_seconds,90),900))),
        updated_at=clock_timestamp()
    FROM picked WHERE event.event_id=picked.event_id
    RETURNING event.*
  )
  SELECT claimed.* FROM claimed;
END;
$function$;

REVOKE ALL ON TABLE public.scraper_cluster_enrichment_handoffs FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON TABLE public.scraper_cluster_enrichment_handoffs TO service_role;
REVOKE ALL ON FUNCTION public.publish_scraper_cluster_enrichment_handoff_results(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.accept_scraper_cluster_enrichment_handoff(text,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.ack_scraper_cluster_enrichment_handoff(text,uuid,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.on_product_enrichment_handoff_queue_terminal() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.claim_scraper_cluster_outbox(text,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.publish_scraper_cluster_enrichment_handoff_results(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.accept_scraper_cluster_enrichment_handoff(text,jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.ack_scraper_cluster_enrichment_handoff(text,uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_scraper_cluster_outbox(text,integer,integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;
