-- Worker-side owner-preserving enrichment result application.
-- Provider credentials and model calls remain coordinator-only.
SET lock_timeout='1500ms';
SET statement_timeout='30s';

ALTER TABLE private.scraper_worker_runtime
  ADD COLUMN IF NOT EXISTS enrichment_handoff_enabled boolean NOT NULL DEFAULT false;

ALTER TABLE public.product_enrichment_queue
  DROP CONSTRAINT IF EXISTS product_enrichment_queue_status_check;
ALTER TABLE public.product_enrichment_queue
  ADD CONSTRAINT product_enrichment_queue_status_check
  CHECK (status IN ('pending','processing','handoff_pending','completed','failed'));

CREATE TABLE IF NOT EXISTS private.scraper_cluster_enrichment_result_receipts (
  source_queue_id uuid NOT NULL,
  idempotency_key text NOT NULL,
  result_sha256 text NOT NULL CHECK (result_sha256 ~ '^[0-9a-f]{64}$'),
  outcome jsonb NOT NULL DEFAULT '{}'::jsonb,
  applied_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(source_queue_id,idempotency_key)
);
ALTER TABLE private.scraper_cluster_enrichment_result_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.scraper_cluster_enrichment_result_receipts FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON private.scraper_cluster_enrichment_result_receipts TO service_role;

CREATE OR REPLACE FUNCTION public.get_scraper_cluster_enrichment_handoff_config()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path='pg_catalog','public','private','vault'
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
  v_enabled := v_runtime.enrichment_handoff_enabled
    AND v_runtime.status IN ('standby','healthy');
  IF v_enabled THEN
    SELECT decrypted_secret INTO v_token
    FROM vault.decrypted_secrets
    WHERE name='scraper_cluster_worker_token'
    LIMIT 1;
    IF v_token IS NULL OR length(v_token)<40 THEN
      RAISE EXCEPTION 'worker_enrichment_handoff_token_missing';
    END IF;
  END IF;
  RETURN jsonb_build_object(
    'available',true,
    'enabled',v_enabled,
    'shard_id',v_runtime.shard_id,
    'coordinator_project_ref',v_runtime.coordinator_project_ref,
    'coordinator_token',CASE WHEN v_enabled THEN v_token ELSE NULL END
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.apply_scraper_cluster_enrichment_result(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path='pg_catalog','public','private','extensions'
SET lock_timeout='1500ms'
SET statement_timeout='10s'
AS $function$
DECLARE
  v_runtime private.scraper_worker_runtime%ROWTYPE;
  v_queue public.product_enrichment_queue%ROWTYPE;
  v_product public.product_extractions%ROWTYPE;
  v_source_queue_id uuid;
  v_key text;
  v_digest text;
  v_existing private.scraper_cluster_enrichment_result_receipts%ROWTYPE;
  v_url text;
  v_fields jsonb;
  v_field_evidence jsonb;
  v_evidence_patch jsonb := '{}'::jsonb;
  v_ean text;
  v_name text;
  v_brand text;
  v_category text;
  v_subcategory text;
  v_ean_verified boolean;
  v_missing jsonb;
  v_status text;
  v_result_status text;
  v_ai_used boolean;
  v_ai_model text;
  v_input_tokens integer;
  v_output_tokens integer;
  v_applied integer := 0;
  v_outcome jsonb;
  v_field text;
BEGIN
  IF p_payload IS NULL OR jsonb_typeof(p_payload)<>'object'
     OR p_payload->>'schema_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(p_payload->'requested_fields') IS DISTINCT FROM 'array'
     OR jsonb_typeof(p_payload->'fields') IS DISTINCT FROM 'object'
     OR jsonb_typeof(p_payload->'field_evidence') IS DISTINCT FROM 'object'
     OR jsonb_typeof(p_payload->'remaining_fields') IS DISTINCT FROM 'array'
     OR jsonb_typeof(p_payload->'ai_input_allowed') IS DISTINCT FROM 'boolean'
     OR jsonb_typeof(p_payload->'confidence') IS DISTINCT FROM 'number' THEN
    RAISE EXCEPTION 'invalid_central_enrichment_result_payload';
  END IF;

  v_source_queue_id := nullif(p_payload->>'source_queue_id','')::uuid;
  v_url := nullif(btrim(p_payload->>'url'),'');
  v_key := nullif(btrim(p_payload->>'idempotency_key'),'');
  v_result_status := coalesce(p_payload->>'result_status','');
  -- JSON number serialization may trim the source numeric scale (0.9800 -> 0.98).
  -- Canonicalize confidence back to its stored numeric(5,4) contract before hashing.
  v_digest := encode(extensions.digest(convert_to(
    jsonb_set(p_payload-'result_sha256','{confidence}',
      to_jsonb((p_payload->>'confidence')::numeric(5,4)),true)::text,
    'UTF8'),'sha256'),'hex');
  IF v_source_queue_id IS NULL OR v_url IS NULL OR length(v_url)>2048
     OR v_key IS DISTINCT FROM 'product-enrichment-result:'||
       coalesce(nullif(p_payload->>'source_shard_id',''),'')||':'||v_source_queue_id::text
     OR p_payload->>'result_sha256' IS DISTINCT FROM v_digest
     OR v_result_status NOT IN ('completed','failed') THEN
    RAISE EXCEPTION 'central_enrichment_result_identity_or_digest_invalid';
  END IF;

  SELECT * INTO v_runtime
  FROM private.scraper_worker_runtime
  WHERE singleton
  FOR SHARE;
  IF NOT FOUND OR v_runtime.shard_id IS DISTINCT FROM p_payload->>'source_shard_id' THEN
    RAISE EXCEPTION 'central_enrichment_result_wrong_owner_shard';
  END IF;

  SELECT * INTO v_existing
  FROM private.scraper_cluster_enrichment_result_receipts
  WHERE source_queue_id=v_source_queue_id AND idempotency_key=v_key
  FOR UPDATE;
  IF FOUND THEN
    IF v_existing.result_sha256 IS DISTINCT FROM v_digest THEN
      RAISE EXCEPTION 'central_enrichment_result_replay_conflict';
    END IF;
    RETURN jsonb_build_object('applied',true,'duplicate',true,'outcome',v_existing.outcome);
  END IF;

  SELECT * INTO v_queue
  FROM public.product_enrichment_queue
  WHERE id=v_source_queue_id AND url=v_url
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'central_enrichment_result_local_queue_missing'; END IF;

  v_outcome := jsonb_build_object(
    'applied',false,
    'stale',NOT (v_queue.status IN ('handoff_pending','processing')),
    'queue_status',v_queue.status
  );
  IF NOT (v_queue.status IN ('handoff_pending','processing')) THEN
    INSERT INTO private.scraper_cluster_enrichment_result_receipts(
      source_queue_id,idempotency_key,result_sha256,outcome
    ) VALUES (v_source_queue_id,v_key,v_digest,v_outcome);
    RETURN v_outcome;
  END IF;

  SELECT * INTO v_product
  FROM public.product_extractions
  WHERE url=v_url
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'central_enrichment_result_local_product_missing'; END IF;

  v_fields := p_payload->'fields';
  v_field_evidence := p_payload->'field_evidence';
  v_ean := v_product.ean;
  v_name := v_product.name;
  v_brand := v_product.brand;
  v_category := v_product.category;
  v_subcategory := v_product.subcategory;
  v_ean_verified := v_product.ean_verified;

  IF p_payload->'requested_fields' @> '["ean"]'::jsonb
     AND nullif(btrim(v_ean),'') IS NULL AND nullif(btrim(v_fields->>'ean'),'') IS NOT NULL THEN
    v_ean := nullif(btrim(v_fields->>'ean'),'');
    v_ean_verified := coalesce((p_payload->>'ean_verified')::boolean,false);
    v_applied := v_applied+1;
    IF v_field_evidence->'ean' IS NOT NULL AND v_field_evidence->'ean'<>'null'::jsonb THEN
      v_evidence_patch := v_evidence_patch || jsonb_build_object('ean',v_field_evidence->'ean');
    END IF;
  END IF;
  IF p_payload->'requested_fields' @> '["name"]'::jsonb
     AND nullif(btrim(v_name),'') IS NULL AND nullif(btrim(v_fields->>'name'),'') IS NOT NULL THEN
    v_name := nullif(btrim(v_fields->>'name'),''); v_applied:=v_applied+1;
    IF v_field_evidence->'name' IS NOT NULL AND v_field_evidence->'name'<>'null'::jsonb THEN
      v_evidence_patch := v_evidence_patch || jsonb_build_object('name',v_field_evidence->'name');
    END IF;
  END IF;
  IF p_payload->'requested_fields' @> '["brand"]'::jsonb
     AND nullif(btrim(v_brand),'') IS NULL AND nullif(btrim(v_fields->>'brand'),'') IS NOT NULL THEN
    v_brand := nullif(btrim(v_fields->>'brand'),''); v_applied:=v_applied+1;
    IF v_field_evidence->'brand' IS NOT NULL AND v_field_evidence->'brand'<>'null'::jsonb THEN
      v_evidence_patch := v_evidence_patch || jsonb_build_object('brand',v_field_evidence->'brand');
    END IF;
  END IF;
  IF p_payload->'requested_fields' @> '["category"]'::jsonb
     AND nullif(btrim(v_category),'') IS NULL AND nullif(btrim(v_fields->>'category'),'') IS NOT NULL THEN
    v_category := nullif(btrim(v_fields->>'category'),''); v_applied:=v_applied+1;
    IF v_field_evidence->'category' IS NOT NULL AND v_field_evidence->'category'<>'null'::jsonb THEN
      v_evidence_patch := v_evidence_patch || jsonb_build_object('category',v_field_evidence->'category');
    END IF;
  END IF;
  IF p_payload->'requested_fields' @> '["subcategory"]'::jsonb
     AND nullif(btrim(v_subcategory),'') IS NULL AND nullif(btrim(v_fields->>'subcategory'),'') IS NOT NULL THEN
    v_subcategory := nullif(btrim(v_fields->>'subcategory'),''); v_applied:=v_applied+1;
    IF v_field_evidence->'subcategory' IS NOT NULL AND v_field_evidence->'subcategory'<>'null'::jsonb THEN
      v_evidence_patch := v_evidence_patch || jsonb_build_object('subcategory',v_field_evidence->'subcategory');
    END IF;
  END IF;

  SELECT coalesce(jsonb_agg(to_jsonb(field) ORDER BY field),'[]'::jsonb)
  INTO v_missing
  FROM (
    SELECT field FROM (VALUES
      ('ean',v_ean),('name',v_name),('brand',v_brand),('category',v_category),('subcategory',v_subcategory)
    ) AS required(field,value)
    WHERE nullif(btrim(value),'') IS NULL
  ) missing;
  v_status := CASE WHEN jsonb_array_length(v_missing)=0 THEN 'complete' ELSE 'partial' END;
  v_ai_used := coalesce(v_product.ai_used,false) OR coalesce((p_payload->>'ai_used')::boolean,false);
  v_ai_model := coalesce(v_product.ai_model,nullif(p_payload->>'ai_model',''));
  v_input_tokens := greatest(coalesce(v_product.ai_input_tokens,0),coalesce((p_payload->>'ai_input_tokens')::integer,0));
  v_output_tokens := greatest(coalesce(v_product.ai_output_tokens,0),coalesce((p_payload->>'ai_output_tokens')::integer,0));

  UPDATE public.product_extractions
  SET ean=v_ean,ean_verified=v_ean_verified,
      name=v_name,brand=v_brand,category=v_category,subcategory=v_subcategory,
      status=v_status,
      confidence=greatest(confidence,coalesce((p_payload->>'confidence')::numeric,0)),
      evidence=coalesce(evidence,'{}'::jsonb)||v_evidence_patch,
      ai_used=v_ai_used,ai_model=v_ai_model,
      ai_input_tokens=v_input_tokens,ai_output_tokens=v_output_tokens,
      last_error=CASE
        WHEN v_result_status='failed' THEN coalesce(p_payload->>'last_error','central_enrichment_failed')
        WHEN jsonb_array_length(v_missing)>0 THEN coalesce(nullif(p_payload->>'last_error',''),'central_enrichment_incomplete')
        ELSE NULL
      END,
      updated_at=now(),fetched_at=now()
  WHERE url=v_url;

  UPDATE public.product_enrichment_queue
  SET status=CASE WHEN v_result_status='failed' THEN 'failed' ELSE 'completed' END,
      missing_fields=v_missing,
      page_excerpt=CASE
        WHEN (p_payload->>'ai_input_allowed')::boolean OR jsonb_array_length(v_missing)=0 THEN ''
        ELSE page_excerpt
      END,
      locked_at=NULL,
      last_error=CASE
        WHEN v_result_status='failed' THEN coalesce(p_payload->>'last_error','central_enrichment_failed')
        WHEN jsonb_array_length(v_missing)>0 THEN coalesce(p_payload->>'last_error','central_enrichment_incomplete')
        ELSE NULL
      END,
      next_attempt_at=now(),updated_at=now()
  WHERE id=v_source_queue_id;

  INSERT INTO public.product_extraction_runs(
    url,domain,status,platform,ai_used,ai_model,ai_input_tokens,ai_output_tokens,duration_ms,error_code
  ) VALUES (
    v_url,v_product.domain,v_status,v_product.platform,
    coalesce((p_payload->>'ai_used')::boolean,false),nullif(p_payload->>'ai_model',''),
    coalesce((p_payload->>'ai_input_tokens')::integer,0),
    coalesce((p_payload->>'ai_output_tokens')::integer,0),0,
    CASE WHEN v_result_status='failed' THEN 'central_enrichment_failed'
         WHEN jsonb_array_length(v_missing)>0 THEN 'central_enrichment_incomplete' ELSE NULL END
  );

  v_outcome := jsonb_build_object(
    'applied',true,'duplicate',false,'fields_written',v_applied,
    'remaining_fields',v_missing,'product_status',v_status,
    'queue_status',CASE WHEN v_result_status='failed' THEN 'failed' ELSE 'completed' END
  );
  INSERT INTO private.scraper_cluster_enrichment_result_receipts(
    source_queue_id,idempotency_key,result_sha256,outcome
  ) VALUES (v_source_queue_id,v_key,v_digest,v_outcome);
  RETURN v_outcome;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_scraper_cluster_enrichment_handoff_config() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_scraper_cluster_enrichment_handoff_config() TO service_role;
REVOKE ALL ON FUNCTION public.apply_scraper_cluster_enrichment_result(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.apply_scraper_cluster_enrichment_result(jsonb) TO service_role;

RESET lock_timeout;
RESET statement_timeout;
