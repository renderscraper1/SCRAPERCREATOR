-- Dedicated, idempotent capture state machine for the independent product benchmark.
-- Additive only: never writes product_extractions, normal queues or retained page HTML.

ALTER TABLE private.product_reference_benchmark_pages
  ADD COLUMN IF NOT EXISTS capture_lease_token uuid,
  ADD COLUMN IF NOT EXISTS capture_lease_expires_at timestamptz,
  ADD COLUMN IF NOT EXISTS capture_attempts smallint NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS capture_next_attempt_at timestamptz;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'private.product_reference_benchmark_pages'::regclass
      AND conname = 'product_reference_benchmark_pages_capture_attempts_check'
  ) THEN
    ALTER TABLE private.product_reference_benchmark_pages
      ADD CONSTRAINT product_reference_benchmark_pages_capture_attempts_check
      CHECK (capture_attempts BETWEEN 0 AND 8);
  END IF;
END;
$$;

CREATE INDEX IF NOT EXISTS product_reference_benchmark_capture_claim_idx
  ON private.product_reference_benchmark_pages (
    capture_status, capture_next_attempt_at, capture_lease_expires_at, partition_name
  )
  WHERE capture_status IN ('pending', 'failed');

COMMENT ON COLUMN private.product_reference_benchmark_pages.capture_lease_token IS
  'Short-lived idempotency token for one dedicated benchmark capture claim.';
COMMENT ON COLUMN private.product_reference_benchmark_pages.capture_attempts IS
  'Number of claims, including claims reclaimed after a worker lease expires.';

CREATE OR REPLACE FUNCTION public.claim_product_reference_benchmark_capture_jobs(
  p_batch_size integer DEFAULT 3,
  p_lease_seconds integer DEFAULT 600,
  p_worker_id text DEFAULT 'benchmark-capture-worker',
  p_shard_id text DEFAULT NULL
)
RETURNS TABLE (
  page_id uuid,
  manifest_id uuid,
  reference_url text,
  root_domain text,
  partition_name text,
  reference_gtin text,
  product_family_key text,
  variant_key text,
  variant_review_status text,
  lease_token uuid,
  lease_expires_at timestamptz,
  capture_attempts smallint,
  page_capture_metadata jsonb
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public', 'private'
SET lock_timeout = '1500ms'
SET statement_timeout = '5s'
AS $function$
DECLARE
  v_candidate record;
  v_token uuid;
  v_now timestamptz;
  v_domains text[] := ARRAY[]::text[];
  v_index integer;
BEGIN
  IF p_batch_size IS NULL OR p_batch_size < 1 OR p_batch_size > 5 THEN
    RAISE EXCEPTION 'benchmark_capture_batch_size_out_of_range';
  END IF;
  IF p_lease_seconds IS NULL OR p_lease_seconds < 30 OR p_lease_seconds > 600 THEN
    RAISE EXCEPTION 'benchmark_capture_lease_out_of_range';
  END IF;
  IF p_worker_id IS NULL OR length(btrim(p_worker_id)) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'benchmark_capture_worker_id_invalid';
  END IF;
  IF p_shard_id IS NOT NULL AND length(btrim(p_shard_id)) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'benchmark_capture_shard_id_invalid';
  END IF;

  FOR v_index IN 1..p_batch_size LOOP
    v_now := clock_timestamp();
    SELECT p.page_id, p.root_domain
      INTO v_candidate
    FROM private.product_reference_benchmark_pages p
    JOIN private.product_reference_benchmark_manifests m
      ON m.manifest_id = p.manifest_id
    WHERE m.status IN ('candidate', 'annotating')
      AND p.robots_status = 'allowed'
      AND p.variant_review_status <> 'ambiguous'
      AND p.capture_status IN ('pending', 'failed')
      AND p.capture_attempts < 8
      AND (p.capture_next_attempt_at IS NULL OR p.capture_next_attempt_at <= v_now)
      AND (p.capture_lease_expires_at IS NULL OR p.capture_lease_expires_at <= v_now)
      AND p.root_domain <> ALL(v_domains)
      AND (
        (
          p_shard_id IS NULL
          AND NOT EXISTS (
            SELECT 1
            FROM public.scraper_cluster_domain_routes d
            WHERE d.domain = lower(regexp_replace(p.root_domain, '^www[.]', ''))
          )
        )
        OR (
          p_shard_id IS NOT NULL
          AND EXISTS (
            SELECT 1
            FROM public.scraper_cluster_domain_routes d
            WHERE d.domain = lower(regexp_replace(p.root_domain, '^www[.]', ''))
              AND d.status = 'active'
              AND d.shard_id = btrim(p_shard_id)
          )
        )
      )
      AND p.capture_metadata #>> '{product_page_url_review,classification}' = 'confirmed_product_detail'
      AND p.capture_metadata #>> '{url_type_review,classification}' = 'confirmed_product_detail'
    ORDER BY
      CASE p.partition_name WHEN 'holdout' THEN 0 WHEN 'validation' THEN 1 ELSE 2 END,
      p.created_at,
      p.page_id
    LIMIT 1
    FOR UPDATE OF p SKIP LOCKED;

    IF NOT FOUND THEN
      EXIT;
    END IF;

    v_token := gen_random_uuid();
    UPDATE private.product_reference_benchmark_pages p
    SET capture_lease_token = v_token,
        capture_lease_expires_at = v_now + make_interval(secs => p_lease_seconds),
        capture_attempts = p.capture_attempts + 1,
        capture_next_attempt_at = NULL,
        capture_metadata = p.capture_metadata || jsonb_build_object(
          'benchmark_capture_lease',
          jsonb_build_object('worker_id', btrim(p_worker_id), 'claimed_at', v_now)
        ),
        updated_at = v_now
    WHERE p.page_id = v_candidate.page_id
    RETURNING
      p.page_id, p.manifest_id, p.reference_url, p.root_domain,
      p.partition_name, p.reference_gtin, p.product_family_key, p.variant_key,
      p.variant_review_status, p.capture_lease_token, p.capture_lease_expires_at, p.capture_attempts,
      p.capture_metadata
    INTO
      page_id, manifest_id, reference_url, root_domain,
      partition_name, reference_gtin, product_family_key, variant_key,
      variant_review_status, lease_token, lease_expires_at, capture_attempts, page_capture_metadata;

    v_domains := array_append(v_domains, v_candidate.root_domain);
    RETURN NEXT;
  END LOOP;
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_product_reference_benchmark_capture_result(
  p_page_id uuid,
  p_lease_token uuid,
  p_capture_status text,
  p_robots_status text,
  p_final_url text DEFAULT NULL,
  p_http_status integer DEFAULT NULL,
  p_page_sha256 text DEFAULT NULL,
  p_error_code text DEFAULT NULL,
  p_retry_after_seconds integer DEFAULT 0,
  p_result_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public', 'private'
SET lock_timeout = '1500ms'
SET statement_timeout = '5s'
AS $function$
DECLARE
  v_page_id uuid;
  v_now timestamptz := clock_timestamp();
  v_metadata jsonb := coalesce(p_result_metadata, '{}'::jsonb);
BEGIN
  IF p_page_id IS NULL OR p_lease_token IS NULL THEN
    RAISE EXCEPTION 'benchmark_capture_lease_identity_invalid';
  END IF;
  IF p_capture_status IS NULL OR p_capture_status NOT IN ('captured', 'blocked', 'failed', 'indeterminate') THEN
    RAISE EXCEPTION 'benchmark_capture_status_invalid';
  END IF;
  IF p_robots_status IS NULL OR p_robots_status NOT IN ('allowed', 'disallowed', 'unknown') THEN
    RAISE EXCEPTION 'benchmark_capture_robots_status_invalid';
  END IF;
  IF p_final_url IS NOT NULL AND (
    length(p_final_url) > 2048 OR p_final_url !~ '^https?://[^[:space:]]+$'
  ) THEN
    RAISE EXCEPTION 'benchmark_capture_final_url_invalid';
  END IF;
  IF p_http_status IS NOT NULL AND p_http_status NOT BETWEEN 100 AND 599 THEN
    RAISE EXCEPTION 'benchmark_capture_http_status_invalid';
  END IF;
  IF p_page_sha256 IS NOT NULL AND p_page_sha256 !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'benchmark_capture_hash_invalid';
  END IF;
  IF jsonb_typeof(v_metadata) <> 'object' OR pg_column_size(v_metadata) > 8192 THEN
    RAISE EXCEPTION 'benchmark_capture_result_metadata_invalid';
  END IF;
  IF v_metadata->>'training_ingestion' IS DISTINCT FROM 'prohibited' THEN
    RAISE EXCEPTION 'benchmark_capture_training_ingestion_must_be_prohibited';
  END IF;
  IF v_metadata->>'html_retained' IS DISTINCT FROM 'false'
     OR v_metadata->>'body_retained' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'benchmark_capture_body_retention_prohibited';
  END IF;
  IF p_capture_status = 'captured' AND (
    p_robots_status <> 'allowed'
    OR p_final_url IS NULL
    OR p_http_status IS NULL OR p_http_status NOT BETWEEN 200 AND 299
    OR p_page_sha256 IS NULL
    OR coalesce(p_error_code, '') <> ''
    OR coalesce(p_retry_after_seconds, 0) <> 0
  ) THEN
    RAISE EXCEPTION 'benchmark_capture_success_evidence_incomplete';
  END IF;
  IF p_capture_status = 'failed' AND (
    p_retry_after_seconds IS NULL OR p_retry_after_seconds NOT BETWEEN 1 AND 86400
  ) THEN
    RAISE EXCEPTION 'benchmark_capture_retry_delay_invalid';
  END IF;
  IF p_capture_status <> 'failed' AND coalesce(p_retry_after_seconds, 0) <> 0 THEN
    RAISE EXCEPTION 'benchmark_capture_unexpected_retry_delay';
  END IF;

  UPDATE private.product_reference_benchmark_pages p
  SET capture_status = p_capture_status,
      robots_status = p_robots_status,
      final_url = p_final_url,
      captured_at = CASE WHEN p_capture_status = 'captured' THEN v_now ELSE NULL END,
      http_status = p_http_status,
      page_sha256 = p_page_sha256,
      capture_next_attempt_at = CASE
        WHEN p_capture_status = 'failed'
          THEN v_now + make_interval(secs => p_retry_after_seconds)
        ELSE NULL
      END,
      capture_metadata = p.capture_metadata || jsonb_build_object(
        'benchmark_capture',
        coalesce(p.capture_metadata->'benchmark_capture', '{}'::jsonb)
          || v_metadata
          || jsonb_build_object(
            'ai_train_no',
              (coalesce(p.capture_metadata #>> '{benchmark_capture,ai_train_no}', 'false') = 'true'
                OR coalesce(v_metadata->>'ai_train_no', 'false') = 'true'),
            'ai_input_no',
              (coalesce(p.capture_metadata #>> '{benchmark_capture,ai_input_no}', 'false') = 'true'
                OR coalesce(v_metadata->>'ai_input_no', 'false') = 'true'),
            'evaluation_only',
              (coalesce(p.capture_metadata #>> '{benchmark_capture,evaluation_only}', 'false') = 'true'
                OR coalesce(v_metadata->>'evaluation_only', 'false') = 'true'
                OR coalesce(v_metadata->>'ai_train_no', 'false') = 'true'
                OR coalesce(v_metadata->>'ai_input_no', 'false') = 'true'),
            'reference_only_signal',
              (coalesce(p.capture_metadata #>> '{benchmark_capture,reference_only_signal}', 'false') = 'true'
                OR coalesce(v_metadata->>'reference_only_signal', 'false') = 'true'),
            'training_ingestion', 'prohibited',
            'html_retained', false,
            'body_retained', false,
            'recorded_at', v_now,
            'result_status', p_capture_status,
            'error_code', p_error_code
          )
          || jsonb_build_object(
            'content_signals_observed',
            coalesce((
              SELECT jsonb_agg(distinct signal)
              FROM jsonb_array_elements_text(
                coalesce(p.capture_metadata #> '{benchmark_capture,content_signals_observed}', '[]'::jsonb)
                || coalesce(v_metadata->'content_signals_observed', '[]'::jsonb)
              ) as observed(signal)
            ), '[]'::jsonb)
          )
      ),
      capture_lease_token = NULL,
      capture_lease_expires_at = NULL,
      updated_at = v_now
  WHERE p.page_id = p_page_id
    AND p.capture_lease_token = p_lease_token
    AND p.capture_lease_expires_at > v_now
  RETURNING p.page_id INTO v_page_id;

  IF v_page_id IS NULL THEN
    RAISE EXCEPTION 'benchmark_capture_lease_lost';
  END IF;

  RETURN jsonb_build_object(
    'page_id', v_page_id,
    'capture_status', p_capture_status,
    'robots_status', p_robots_status,
    'retry_after_seconds', coalesce(p_retry_after_seconds, 0)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_product_reference_benchmark_capture_status()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public', 'private'
AS $function$
  SELECT jsonb_build_object(
    'total_pages', count(*),
    'pending', count(*) FILTER (WHERE p.capture_status = 'pending'),
    'leased', count(*) FILTER (
      WHERE p.capture_lease_token IS NOT NULL
        AND p.capture_lease_expires_at > now()
    ),
    'captured', count(*) FILTER (WHERE p.capture_status = 'captured'),
    'blocked', count(*) FILTER (WHERE p.capture_status = 'blocked'),
    'failed', count(*) FILTER (WHERE p.capture_status = 'failed'),
    'indeterminate', count(*) FILTER (WHERE p.capture_status = 'indeterminate'),
    'eligible_pending', count(*) FILTER (
      WHERE m.status IN ('candidate', 'annotating')
        AND p.capture_status IN ('pending', 'failed')
        AND p.robots_status = 'allowed'
        AND p.variant_review_status <> 'ambiguous'
        AND p.capture_attempts < 8
        AND (p.capture_next_attempt_at IS NULL OR p.capture_next_attempt_at <= now())
        AND (p.capture_lease_expires_at IS NULL OR p.capture_lease_expires_at <= now())
        AND p.capture_metadata #>> '{product_page_url_review,classification}' = 'confirmed_product_detail'
        AND p.capture_metadata #>> '{url_type_review,classification}' = 'confirmed_product_detail'
    ),
    'evaluation_only_ai_train_no', count(*) FILTER (
      WHERE (
        p.capture_metadata #>> '{product_page_url_review,evaluation_only}' = 'true'
        OR p.capture_metadata #>> '{benchmark_capture,ai_train_no}' = 'true'
      )
        AND p.capture_metadata #>> '{product_page_url_review,classification}' = 'confirmed_product_detail'
        AND p.capture_metadata #>> '{url_type_review,classification}' = 'confirmed_product_detail'
    ),
    'html_retained', false,
    'product_extractions_written', false
  )
  FROM private.product_reference_benchmark_pages p
  JOIN private.product_reference_benchmark_manifests m ON m.manifest_id = p.manifest_id;
$function$;

REVOKE ALL ON FUNCTION public.claim_product_reference_benchmark_capture_jobs(integer, integer, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_product_reference_benchmark_capture_result(
  uuid, uuid, text, text, text, integer, text, text, integer, jsonb
) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_product_reference_benchmark_capture_status()
  FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.claim_product_reference_benchmark_capture_jobs(integer, integer, text, text)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.record_product_reference_benchmark_capture_result(
  uuid, uuid, text, text, text, integer, text, text, integer, jsonb
) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_product_reference_benchmark_capture_status()
  TO service_role;

COMMENT ON FUNCTION public.claim_product_reference_benchmark_capture_jobs(integer, integer, text, text) IS
  'Claims at most five manually confirmed product-detail benchmark URLs, one per root domain per batch, using expiring idempotency leases. Coordinator claims exclude all routed domains; shard claims require an active matching owner route. Only service_role may execute.';
COMMENT ON FUNCTION public.record_product_reference_benchmark_capture_result(uuid, uuid, text, text, text, integer, text, text, integer, jsonb) IS
  'Records a hash-only benchmark capture result for a live lease. No HTML body is accepted or retained; AI-train=no remains evaluation-only and training ingestion is prohibited.';
