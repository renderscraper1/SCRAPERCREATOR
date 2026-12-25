-- Bounded, on-demand EAN shadow collection from independently labelled URLs.
-- This creates an isolated capture ledger. It does not touch product rows, normal queues,
-- cron, workers, Gemini, or extraction precedence.

CREATE TABLE IF NOT EXISTS private.ean_shadow_reference_captures (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  source_blob_sha text NOT NULL
    REFERENCES private.ean_reference_corpus_sources(source_blob_sha) ON DELETE RESTRICT,
  normalized_url text NOT NULL,
  reference_url text NOT NULL,
  reference_domain text NOT NULL,
  reference_platform text NOT NULL,
  reference_ean text NOT NULL CHECK (private.is_valid_reference_gtin(reference_ean)),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending','processing','succeeded','blocked','failed')),
  attempts smallint NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 2),
  lease_token uuid,
  lease_until timestamptz,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_attempt_at timestamptz,
  http_status integer CHECK (http_status IS NULL OR http_status BETWEEN 100 AND 599),
  last_error_code text CHECK (last_error_code IS NULL OR last_error_code ~ '^[a-z0-9_]{1,64}$'),
  extracted_ean text,
  extracted_ean_checksum_valid boolean,
  selected_ean_method text,
  ean_strategy_trials jsonb NOT NULL DEFAULT '[]'::jsonb
    CHECK (jsonb_typeof(ean_strategy_trials) = 'array'),
  page_sha256 text CHECK (page_sha256 IS NULL OR page_sha256 ~ '^[0-9a-f]{64}$'),
  duration_ms integer CHECK (duration_ms IS NULL OR duration_ms BETWEEN 0 AND 60000),
  captured_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (source_blob_sha, normalized_url)
);

CREATE INDEX IF NOT EXISTS ean_shadow_reference_captures_claim_idx
  ON private.ean_shadow_reference_captures (status, next_attempt_at, reference_platform, normalized_url);

CREATE INDEX IF NOT EXISTS ean_shadow_reference_captures_domain_cooldown_idx
  ON private.ean_shadow_reference_captures (reference_domain, status, captured_at DESC);

CREATE INDEX IF NOT EXISTS ean_shadow_reference_captures_domain_attempt_idx
  ON private.ean_shadow_reference_captures (reference_domain, last_attempt_at DESC);

REVOKE ALL ON TABLE private.ean_shadow_reference_captures FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.ean_shadow_reference_captures TO service_role;

CREATE OR REPLACE FUNCTION public.prepare_ean_reference_shadow_collection(p_limit integer DEFAULT 300)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog, private, public
AS $function$
DECLARE
  v_inserted integer := 0;
  v_total integer := 0;
  v_pending integer := 0;
  v_succeeded integer := 0;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 300 THEN
    RAISE EXCEPTION 'ean_shadow_collection_limit_out_of_range';
  END IF;

  WITH current_source AS (
    SELECT source_blob_sha
    FROM private.ean_reference_corpus_sources
    WHERE is_current = true
  ),
  pages AS (
    SELECT
      reference.*,
      lpad(reference.reference_ean, 14, '0') AS reference_gtin_key,
      mod(abs(hashtext(
        'ean-ground-truth-domain-v1|' || reference.reference_domain
      )::bigint), 10000) < 2000 AS domain_holdout
    FROM private.ean_reference_corpus reference
    JOIN current_source source USING (source_blob_sha)
  ),
  eligible AS (
    SELECT holdout.*
    FROM pages holdout
    WHERE holdout.domain_holdout = true
      AND NOT EXISTS (
        SELECT 1
        FROM pages training
        WHERE training.domain_holdout = false
          AND training.reference_gtin_key = holdout.reference_gtin_key
      )
      AND NOT EXISTS (
        SELECT 1
        FROM private.ean_shadow_ground_truth_pages already_sampled
        WHERE already_sampled.normalized_url = holdout.normalized_url
      )
  ),
  selected AS (
    SELECT *
    FROM eligible
    ORDER BY
      reference_platform,
      md5('ean-shadow-campaign-v1|' || reference_domain || '|' || normalized_url)
    LIMIT p_limit
  )
  INSERT INTO private.ean_shadow_reference_captures (
    source_blob_sha,
    normalized_url,
    reference_url,
    reference_domain,
    reference_platform,
    reference_ean
  )
  SELECT
    source_blob_sha,
    normalized_url,
    reference_url,
    reference_domain,
    reference_platform,
    reference_ean
  FROM selected
  ON CONFLICT (source_blob_sha, normalized_url) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;

  SELECT
    count(*)::integer,
    count(*) FILTER (WHERE status = 'pending')::integer,
    count(*) FILTER (WHERE status = 'succeeded')::integer
  INTO v_total, v_pending, v_succeeded
  FROM private.ean_shadow_reference_captures
  WHERE source_blob_sha = (
    SELECT source_blob_sha FROM private.ean_reference_corpus_sources WHERE is_current = true
  );

  RETURN jsonb_build_object(
    'inserted', v_inserted,
    'total', v_total,
    'pending', v_pending,
    'succeeded', v_succeeded,
    'selection', 'unseen_domain_and_gtin_disjoint',
    'campaign_limit', p_limit,
    'network_requests_performed', 0
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.claim_ean_reference_shadow_jobs(
  p_batch_size integer DEFAULT 5,
  p_lease_seconds integer DEFAULT 120
)
RETURNS TABLE (
  id uuid,
  reference_url text,
  reference_domain text,
  reference_platform text,
  reference_ean text,
  lease_token uuid,
  attempts smallint
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog, private, public
AS $function$
DECLARE
  v_candidate record;
  v_job private.ean_shadow_reference_captures%ROWTYPE;
  v_claimed_domains text[] := ARRAY[]::text[];
  v_claimed_count integer := 0;
  v_now timestamptz := clock_timestamp();
BEGIN
  IF p_batch_size IS NULL OR p_batch_size < 1 OR p_batch_size > 5 THEN
    RAISE EXCEPTION 'ean_shadow_collection_batch_size_out_of_range';
  END IF;
  IF p_lease_seconds IS NULL OR p_lease_seconds < 30 OR p_lease_seconds > 300 THEN
    RAISE EXCEPTION 'ean_shadow_collection_lease_out_of_range';
  END IF;

  UPDATE private.ean_shadow_reference_captures
  SET status = 'pending',
      lease_token = NULL,
      lease_until = NULL,
      next_attempt_at = v_now,
      updated_at = v_now
  WHERE status = 'processing'
    AND lease_until < v_now
    AND attempts < 2;

  UPDATE private.ean_shadow_reference_captures
  SET status = 'failed',
      lease_token = NULL,
      lease_until = NULL,
      last_error_code = coalesce(last_error_code, 'lease_expired'),
      updated_at = v_now
  WHERE status = 'processing'
    AND lease_until < v_now
    AND attempts >= 2;

  FOR v_candidate IN
    SELECT capture.id, capture.reference_domain
    FROM private.ean_shadow_reference_captures capture
    WHERE capture.status = 'pending'
      AND capture.next_attempt_at <= v_now
      AND capture.attempts < 2
      AND NOT EXISTS (
        SELECT 1
        FROM private.ean_shadow_reference_captures active
        WHERE active.reference_domain = capture.reference_domain
          AND active.status = 'processing'
          AND active.lease_until > v_now
      )
      AND NOT EXISTS (
        SELECT 1
        FROM private.ean_shadow_reference_captures recent
        WHERE recent.reference_domain = capture.reference_domain
          AND recent.last_attempt_at > v_now - interval '60 seconds'
      )
      AND NOT EXISTS (
        SELECT 1
        FROM private.ean_shadow_reference_captures recent_success
        WHERE recent_success.reference_domain = capture.reference_domain
          AND recent_success.status = 'succeeded'
          AND recent_success.captured_at > v_now - interval '5 minutes'
      )
    ORDER BY
      capture.reference_platform,
      md5('ean-shadow-claim-v1|' || capture.normalized_url),
      capture.id
    FOR UPDATE OF capture SKIP LOCKED
  LOOP
    IF v_candidate.reference_domain = ANY(v_claimed_domains) THEN
      CONTINUE;
    END IF;

    -- Serialize concurrent claims for the same root domain until this RPC commits.
    IF NOT pg_try_advisory_xact_lock(hashtextextended(
      'ean-reference-shadow-domain|' || v_candidate.reference_domain, 0
    )) THEN
      CONTINUE;
    END IF;

    UPDATE private.ean_shadow_reference_captures capture
    SET status = 'processing',
        attempts = capture.attempts + 1,
        last_attempt_at = v_now,
        lease_token = gen_random_uuid(),
        lease_until = v_now + make_interval(secs => p_lease_seconds),
        updated_at = v_now
    WHERE capture.id = v_candidate.id
    RETURNING capture.* INTO v_job;

    id := v_job.id;
    reference_url := v_job.reference_url;
    reference_domain := v_job.reference_domain;
    reference_platform := v_job.reference_platform;
    reference_ean := v_job.reference_ean;
    lease_token := v_job.lease_token;
    attempts := v_job.attempts;
    RETURN NEXT;

    v_claimed_domains := array_append(v_claimed_domains, v_job.reference_domain);
    v_claimed_count := v_claimed_count + 1;
    IF v_claimed_count >= p_batch_size THEN
      EXIT;
    END IF;
  END LOOP;
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_ean_reference_shadow_result(
  p_job_id uuid,
  p_lease_token uuid,
  p_status text,
  p_http_status integer DEFAULT NULL,
  p_error_code text DEFAULT NULL,
  p_extracted_ean text DEFAULT NULL,
  p_extracted_ean_checksum_valid boolean DEFAULT NULL,
  p_selected_ean_method text DEFAULT NULL,
  p_ean_strategy_trials jsonb DEFAULT '[]'::jsonb,
  p_page_sha256 text DEFAULT NULL,
  p_duration_ms integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog, private, public
AS $function$
DECLARE
  v_job private.ean_shadow_reference_captures%ROWTYPE;
  v_next_status text;
  v_next_attempt timestamptz;
BEGIN
  IF p_status IS NULL OR p_status NOT IN ('succeeded','blocked','failed') THEN
    RAISE EXCEPTION 'ean_shadow_result_status_invalid';
  END IF;
  IF p_http_status IS NOT NULL AND p_http_status NOT BETWEEN 100 AND 599 THEN
    RAISE EXCEPTION 'ean_shadow_http_status_invalid';
  END IF;
  IF p_error_code IS NOT NULL AND p_error_code !~ '^[a-z0-9_]{1,64}$' THEN
    RAISE EXCEPTION 'ean_shadow_error_code_invalid';
  END IF;
  IF p_extracted_ean IS NOT NULL AND length(p_extracted_ean) > 24 THEN
    RAISE EXCEPTION 'ean_shadow_extracted_ean_too_long';
  END IF;
  IF p_selected_ean_method IS NOT NULL AND length(p_selected_ean_method) > 96 THEN
    RAISE EXCEPTION 'ean_shadow_method_too_long';
  END IF;
  IF CASE
       WHEN jsonb_typeof(coalesce(p_ean_strategy_trials, '[]'::jsonb)) <> 'array' THEN true
       ELSE jsonb_array_length(coalesce(p_ean_strategy_trials, '[]'::jsonb)) > 20
         OR length(coalesce(p_ean_strategy_trials, '[]'::jsonb)::text) > 40000
     END THEN
    RAISE EXCEPTION 'ean_shadow_trials_payload_invalid';
  END IF;
  IF p_status = 'succeeded' AND jsonb_array_length(coalesce(p_ean_strategy_trials, '[]'::jsonb)) = 0 THEN
    RAISE EXCEPTION 'ean_shadow_success_requires_trials';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(coalesce(p_ean_strategy_trials, '[]'::jsonb)) trial(value)
    WHERE jsonb_typeof(trial.value) <> 'object'
       OR trial.value->>'field' IS DISTINCT FROM 'ean'
       OR trial.value->>'attempted' IS DISTINCT FROM 'true'
       OR left(coalesce(trial.value->>'strategy_id', ''), 4) <> 'ean:'
       OR length(coalesce(trial.value->>'strategy_id', '')) > 96
       OR CASE
            WHEN jsonb_typeof(coalesce(trial.value->'candidate_values', '[]'::jsonb)) <> 'array' THEN true
            ELSE jsonb_array_length(coalesce(trial.value->'candidate_values', '[]'::jsonb)) > 3
          END
  ) THEN
    RAISE EXCEPTION 'ean_shadow_trials_must_be_ean_only';
  END IF;
  IF coalesce(p_extracted_ean_checksum_valid, false)
     AND NOT private.is_valid_reference_gtin(p_extracted_ean) THEN
    RAISE EXCEPTION 'ean_shadow_checksum_flag_mismatch';
  END IF;
  IF p_page_sha256 IS NOT NULL AND p_page_sha256 !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'ean_shadow_page_sha256_invalid';
  END IF;
  IF p_duration_ms IS NOT NULL AND p_duration_ms NOT BETWEEN 0 AND 60000 THEN
    RAISE EXCEPTION 'ean_shadow_duration_invalid';
  END IF;

  SELECT *
  INTO v_job
  FROM private.ean_shadow_reference_captures capture
  WHERE capture.id = p_job_id
  FOR UPDATE;

  IF NOT FOUND OR v_job.status <> 'processing' OR v_job.lease_token IS DISTINCT FROM p_lease_token THEN
    RAISE EXCEPTION 'ean_shadow_lease_mismatch';
  END IF;

  IF p_status = 'succeeded' THEN
    UPDATE private.ean_shadow_reference_captures
    SET status = 'succeeded',
        lease_token = NULL,
        lease_until = NULL,
        http_status = p_http_status,
        last_error_code = NULL,
        extracted_ean = nullif(left(coalesce(p_extracted_ean, ''), 24), ''),
        extracted_ean_checksum_valid = coalesce(p_extracted_ean_checksum_valid, false),
        selected_ean_method = nullif(left(coalesce(p_selected_ean_method, ''), 96), ''),
        ean_strategy_trials = coalesce(p_ean_strategy_trials, '[]'::jsonb),
        page_sha256 = p_page_sha256,
        duration_ms = p_duration_ms,
        captured_at = now(),
        updated_at = now()
    WHERE id = p_job_id;
    v_next_status := 'succeeded';
  ELSIF p_status = 'blocked' THEN
    UPDATE private.ean_shadow_reference_captures
    SET status = 'blocked',
        lease_token = NULL,
        lease_until = NULL,
        http_status = p_http_status,
        last_error_code = p_error_code,
        duration_ms = p_duration_ms,
        captured_at = now(),
        updated_at = now()
    WHERE id = p_job_id;
    v_next_status := 'blocked';
  ELSE
    v_next_status := CASE WHEN v_job.attempts < 2 THEN 'pending' ELSE 'failed' END;
    v_next_attempt := CASE WHEN v_job.attempts < 2 THEN now() + interval '15 minutes' ELSE NULL END;
    UPDATE private.ean_shadow_reference_captures
    SET status = v_next_status,
        lease_token = NULL,
        lease_until = NULL,
        http_status = p_http_status,
        last_error_code = p_error_code,
        next_attempt_at = coalesce(v_next_attempt, next_attempt_at),
        duration_ms = p_duration_ms,
        updated_at = now()
    WHERE id = p_job_id;
  END IF;

  RETURN jsonb_build_object(
    'id', p_job_id,
    'status', v_next_status,
    'attempts', v_job.attempts,
    'next_attempt_at', v_next_attempt
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_ean_reference_shadow_collection_status()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO pg_catalog, private, public
AS $function$
  SELECT jsonb_build_object(
    'total', count(*),
    'pending', count(*) FILTER (WHERE status = 'pending'),
    'processing', count(*) FILTER (WHERE status = 'processing'),
    'succeeded', count(*) FILTER (WHERE status = 'succeeded'),
    'blocked', count(*) FILTER (WHERE status = 'blocked'),
    'failed', count(*) FILTER (WHERE status = 'failed'),
    'distinct_domains_succeeded', count(DISTINCT reference_domain) FILTER (WHERE status = 'succeeded'),
    'platforms_succeeded', coalesce((
      SELECT jsonb_object_agg(platform, platform_count)
      FROM (
        SELECT reference_platform AS platform, count(*) AS platform_count
        FROM private.ean_shadow_reference_captures
        WHERE status = 'succeeded'
        GROUP BY reference_platform
      ) platform_counts
    ), '{}'::jsonb),
    'network_requests_succeeded', count(*) FILTER (WHERE status = 'succeeded')
  )
  FROM private.ean_shadow_reference_captures;
$function$;

CREATE OR REPLACE VIEW private.ean_shadow_ground_truth_pages
WITH (security_invoker = true)
AS
WITH current_source AS (
  SELECT source_blob_sha
  FROM private.ean_reference_corpus_sources
  WHERE is_current = true
),
normalized_extractions AS (
  SELECT
    pe.id AS extraction_id,
    pe.url AS extraction_url,
    pe.domain AS extraction_domain,
    pe.platform AS extraction_platform,
    pe.name AS extracted_name,
    pe.ean AS extracted_ean,
    coalesce(pe.ean_verified, false) AS extracted_ean_checksum_verified,
    pe.identity_status,
    pe.evidence,
    pe.fetched_at,
    replace(split_part(lower(pe.url), '#', 1), '://www.', '://') AS normalized_url
  FROM public.product_extractions pe
  WHERE pe.url IS NOT NULL
    AND pe.evidence->'_strategy_shadow'->>'mode' = 'shadow'
    AND pe.evidence->'_strategy_shadow'->>'sampled' = 'true'
    AND pe.evidence->'_strategy_trials'->>'mode' = 'shadow'
    AND jsonb_typeof(pe.evidence->'_strategy_trials'->'trials') = 'array'

  UNION ALL

  SELECT
    capture.id AS extraction_id,
    capture.reference_url AS extraction_url,
    capture.reference_domain AS extraction_domain,
    capture.reference_platform AS extraction_platform,
    NULL::text AS extracted_name,
    capture.extracted_ean,
    coalesce(capture.extracted_ean_checksum_valid, false) AS extracted_ean_checksum_verified,
    'unmatched'::text AS identity_status,
    jsonb_build_object(
      'ean', CASE WHEN capture.selected_ean_method IS NULL THEN '{}'::jsonb
                  ELSE jsonb_build_object('method', capture.selected_ean_method) END,
      '_strategy_shadow', jsonb_build_object(
        'version', 1, 'mode', 'shadow', 'sampled', true, 'sample_rate', 1,
        'sampling_mode', 'explicit_reference_benchmark', 'selection_changed', false
      ),
      '_strategy_trials', jsonb_build_object(
        'version', 1, 'mode', 'shadow', 'selection_changed', false,
        'strategy_count', jsonb_array_length(capture.ean_strategy_trials),
        'candidate_count', coalesce((
          SELECT sum(CASE WHEN coalesce(trial.value->>'candidate_count','') ~ '^[0-9]+$'
                          THEN (trial.value->>'candidate_count')::integer ELSE 0 END)
          FROM jsonb_array_elements(capture.ean_strategy_trials) trial(value)
        ), 0),
        'trials', capture.ean_strategy_trials
      )
    ) AS evidence,
    capture.captured_at AS fetched_at,
    capture.normalized_url
  FROM private.ean_shadow_reference_captures capture
  WHERE capture.status = 'succeeded'
    AND jsonb_typeof(capture.ean_strategy_trials) = 'array'
    AND jsonb_array_length(capture.ean_strategy_trials) > 0
),
ranked_extractions AS (
  SELECT
    normalized_extractions.*,
    row_number() OVER (
      PARTITION BY normalized_url
      ORDER BY fetched_at DESC NULLS LAST, extraction_id DESC
    ) AS url_rank
  FROM normalized_extractions
)
SELECT
  reference.source_blob_sha,
  reference.normalized_url,
  reference.reference_url,
  reference.reference_domain,
  reference.reference_platform,
  reference.reference_ean,
  extraction.extraction_id,
  extraction.extraction_url,
  extraction.extraction_domain,
  extraction.extraction_platform,
  extraction.extracted_name,
  extraction.extracted_ean,
  extraction.extracted_ean_checksum_verified,
  extraction.identity_status,
  extraction.evidence->'ean'->>'method' AS selected_ean_method,
  (
    SELECT coalesce(jsonb_agg(trial.value ORDER BY trial.ordinality), '[]'::jsonb)
    FROM jsonb_array_elements(extraction.evidence->'_strategy_trials'->'trials')
      WITH ORDINALITY AS trial(value, ordinality)
    WHERE trial.value->>'field' = 'ean'
  ) AS ean_strategy_trials,
  extraction.fetched_at
FROM private.ean_reference_corpus reference
JOIN current_source source
  ON source.source_blob_sha = reference.source_blob_sha
JOIN ranked_extractions extraction
  ON extraction.normalized_url = reference.normalized_url
 AND extraction.url_rank = 1;

COMMENT ON VIEW private.ean_shadow_ground_truth_pages IS
  'Exact URL matches between the current independent GTIN reference corpus and read-only shadow trial captures. Checksum validity is not product identity proof.';

REVOKE ALL ON TABLE private.ean_shadow_reference_captures FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.prepare_ean_reference_shadow_collection(integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_ean_reference_shadow_jobs(integer, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_ean_reference_shadow_result(uuid, uuid, text, integer, text, text, boolean, text, jsonb, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_ean_reference_shadow_collection_status() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE private.ean_shadow_ground_truth_pages FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.ean_shadow_reference_captures TO service_role;
GRANT EXECUTE ON FUNCTION public.prepare_ean_reference_shadow_collection(integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_ean_reference_shadow_jobs(integer, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.record_ean_reference_shadow_result(uuid, uuid, text, integer, text, text, boolean, text, jsonb, text, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_ean_reference_shadow_collection_status() TO service_role;
GRANT SELECT ON TABLE private.ean_shadow_ground_truth_pages TO service_role;

       OR CASE
            WHEN jsonb_typeof(coalesce(trial.value->'candidate_values', '[]'::jsonb)) <> 'array' THEN true
            ELSE jsonb_array_length(coalesce(trial.value->'candidate_values', '[]'::jsonb)) > 3
          END
  ) THEN
    RAISE EXCEPTION 'ean_shadow_trials_must_be_ean_only';
  END IF;
  IF coalesce(p_extracted_ean_checksum_valid, false)
     AND NOT private.is_valid_reference_gtin(p_extracted_ean) THEN
    RAISE EXCEPTION 'ean_shadow_checksum_flag_mismatch';
  END IF;
  IF p_page_sha256 IS NOT NULL AND p_page_sha256 !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'ean_shadow_page_sha256_invalid';
  END IF;
  IF p_duration_ms IS NOT NULL AND p_duration_ms NOT BETWEEN 0 AND 60000 THEN
    RAISE EXCEPTION 'ean_shadow_duration_invalid';
  END IF;

  SELECT *
  INTO v_job
  FROM private.ean_shadow_reference_captures capture
  WHERE capture.id = p_job_id
  FOR UPDATE;

  IF NOT FOUND OR v_job.status <> 'processing' OR v_job.lease_token IS DISTINCT FROM p_lease_token THEN
    RAISE EXCEPTION 'ean_shadow_lease_mismatch';
  END IF;

  IF p_status = 'succeeded' THEN
    UPDATE private.ean_shadow_reference_captures
    SET status = 'succeeded',
        lease_token = NULL,
        lease_until = NULL,
        http_status = p_http_status,
        last_error_code = NULL,
        extracted_ean = nullif(left(coalesce(p_extracted_ean, ''), 24), ''),
        extracted_ean_checksum_valid = coalesce(p_extracted_ean_checksum_valid, false),
        selected_ean_method = nullif(left(coalesce(p_selected_ean_method, ''), 96), ''),
        ean_strategy_trials = coalesce(p_ean_strategy_trials, '[]'::jsonb),
        page_sha256 = p_page_sha256,
        duration_ms = p_duration_ms,
        captured_at = now(),
        updated_at = now()
    WHERE id = p_job_id;
    v_next_status := 'succeeded';
  ELSIF p_status = 'blocked' THEN
    UPDATE private.ean_shadow_reference_captures
    SET status = 'blocked',
        lease_token = NULL,
        lease_until = NULL,
        http_status = p_http_status,
        last_error_code = p_error_code,
        duration_ms = p_duration_ms,
        captured_at = now(),
        updated_at = now()
    WHERE id = p_job_id;
    v_next_status := 'blocked';
  ELSE
    v_next_status := CASE WHEN v_job.attempts < 2 THEN 'pending' ELSE 'failed' END;
    v_next_attempt := CASE WHEN v_job.attempts < 2 THEN now() + interval '15 minutes' ELSE NULL END;
    UPDATE private.ean_shadow_reference_captures
    SET status = v_next_status,
        lease_token = NULL,
        lease_until = NULL,
        http_status = p_http_status,
        last_error_code = p_error_code,
        next_attempt_at = coalesce(v_next_attempt, next_attempt_at),
        duration_ms = p_duration_ms,
        updated_at = now()
    WHERE id = p_job_id;
  END IF;

  RETURN jsonb_build_object(
    'id', p_job_id,
    'status', v_next_status,
    'attempts', v_job.attempts,
    'next_attempt_at', v_next_attempt
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_ean_reference_shadow_collection_status()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO pg_catalog, private, public
AS $function$
  SELECT jsonb_build_object(
    'total', count(*),
    'pending', count(*) FILTER (WHERE status = 'pending'),
    'processing', count(*) FILTER (WHERE status = 'processing'),
    'succeeded', count(*) FILTER (WHERE status = 'succeeded'),
    'blocked', count(*) FILTER (WHERE status = 'blocked'),
    'failed', count(*) FILTER (WHERE status = 'failed'),
    'distinct_domains_succeeded', count(DISTINCT reference_domain) FILTER (WHERE status = 'succeeded'),
    'platforms_succeeded', coalesce((
      SELECT jsonb_object_agg(platform, platform_count)
      FROM (
        SELECT reference_platform AS platform, count(*) AS platform_count
        FROM private.ean_shadow_reference_captures
        WHERE status = 'succeeded'
        GROUP BY reference_platform
      ) platform_counts
    ), '{}'::jsonb),
    'network_requests_succeeded', count(*) FILTER (WHERE status = 'succeeded')
  )
  FROM private.ean_shadow_reference_captures;
$function$;

CREATE OR REPLACE VIEW private.ean_shadow_ground_truth_pages
WITH (security_invoker = true)
AS
WITH current_source AS (
  SELECT source_blob_sha
  FROM private.ean_reference_corpus_sources
  WHERE is_current = true
),
normalized_extractions AS (
  SELECT
    pe.id AS extraction_id,
    pe.url AS extraction_url,
    pe.domain AS extraction_domain,
    pe.platform AS extraction_platform,
    pe.name AS extracted_name,
    pe.ean AS extracted_ean,
    coalesce(pe.ean_verified, false) AS extracted_ean_checksum_verified,
    pe.identity_status,
    pe.evidence,
    pe.fetched_at,
    replace(split_part(lower(pe.url), '#', 1), '://www.', '://') AS normalized_url
  FROM public.product_extractions pe
  WHERE pe.url IS NOT NULL
    AND pe.evidence->'_strategy_shadow'->>'mode' = 'shadow'
    AND pe.evidence->'_strategy_shadow'->>'sampled' = 'true'
    AND pe.evidence->'_strategy_trials'->>'mode' = 'shadow'
    AND jsonb_typeof(pe.evidence->'_strategy_trials'->'trials') = 'array'

  UNION ALL

  SELECT
    capture.id AS extraction_id,
    capture.reference_url AS extraction_url,
    capture.reference_domain AS extraction_domain,
    capture.reference_platform AS extraction_platform,
    NULL::text AS extracted_name,
    capture.extracted_ean,
    coalesce(capture.extracted_ean_checksum_valid, false) AS extracted_ean_checksum_verified,
    'unmatched'::text AS identity_status,
    jsonb_build_object(
      'ean', CASE WHEN capture.selected_ean_method IS NULL THEN '{}'::jsonb
                  ELSE jsonb_build_object('method', capture.selected_ean_method) END,
      '_strategy_shadow', jsonb_build_object(
        'version', 1, 'mode', 'shadow', 'sampled', true, 'sample_rate', 1,
        'sampling_mode', 'explicit_reference_benchmark', 'selection_changed', false
      ),
      '_strategy_trials', jsonb_build_object(
        'version', 1, 'mode', 'shadow', 'selection_changed', false,
        'strategy_count', jsonb_array_length(capture.ean_strategy_trials),
        'candidate_count', coalesce((
          SELECT sum(CASE WHEN coalesce(trial.value->>'candidate_count','') ~ '^[0-9]+$'
                          THEN (trial.value->>'candidate_count')::integer ELSE 0 END)
          FROM jsonb_array_elements(capture.ean_strategy_trials) trial(value)
        ), 0),
        'trials', capture.ean_strategy_trials
      )
    ) AS evidence,
    capture.captured_at AS fetched_at,
    capture.normalized_url
  FROM private.ean_shadow_reference_captures capture
  WHERE capture.status = 'succeeded'
    AND jsonb_typeof(capture.ean_strategy_trials) = 'array'
    AND jsonb_array_length(capture.ean_strategy_trials) > 0
),
ranked_extractions AS (
  SELECT
    normalized_extractions.*,
    row_number() OVER (
      PARTITION BY normalized_url
      ORDER BY fetched_at DESC NULLS LAST, extraction_id DESC
    ) AS url_rank
  FROM normalized_extractions
)
SELECT
  reference.source_blob_sha,
  reference.normalized_url,
  reference.reference_url,
  reference.reference_domain,
  reference.reference_platform,
  reference.reference_ean,
  extraction.extraction_id,
  extraction.extraction_url,
  extraction.extraction_domain,
  extraction.extraction_platform,
  extraction.extracted_name,
  extraction.extracted_ean,
  extraction.extracted_ean_checksum_verified,
  extraction.identity_status,
  extraction.evidence->'ean'->>'method' AS selected_ean_method,
  (
    SELECT coalesce(jsonb_agg(trial.value ORDER BY trial.ordinality), '[]'::jsonb)
    FROM jsonb_array_elements(extraction.evidence->'_strategy_trials'->'trials')
      WITH ORDINALITY AS trial(value, ordinality)
    WHERE trial.value->>'field' = 'ean'
  ) AS ean_strategy_trials,
  extraction.fetched_at
FROM private.ean_reference_corpus reference
JOIN current_source source
  ON source.source_blob_sha = reference.source_blob_sha
JOIN ranked_extractions extraction
  ON extraction.normalized_url = reference.normalized_url
 AND extraction.url_rank = 1;

COMMENT ON VIEW private.ean_shadow_ground_truth_pages IS
  'Exact URL matches between the current independent GTIN reference corpus and read-only shadow trial captures. Checksum validity is not product identity proof.';

REVOKE ALL ON TABLE private.ean_shadow_reference_captures FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.prepare_ean_reference_shadow_collection(integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_ean_reference_shadow_jobs(integer, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_ean_reference_shadow_result(uuid, uuid, text, integer, text, text, boolean, text, jsonb, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_ean_reference_shadow_collection_status() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE private.ean_shadow_ground_truth_pages FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.ean_shadow_reference_captures TO service_role;
GRANT EXECUTE ON FUNCTION public.prepare_ean_reference_shadow_collection(integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_ean_reference_shadow_jobs(integer, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.record_ean_reference_shadow_result(uuid, uuid, text, integer, text, text, boolean, text, jsonb, text, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_ean_reference_shadow_collection_status() TO service_role;
GRANT SELECT ON TABLE private.ean_shadow_ground_truth_pages TO service_role;
