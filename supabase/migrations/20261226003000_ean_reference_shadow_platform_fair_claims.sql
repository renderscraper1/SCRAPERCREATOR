-- Remove lexicographic platform bias from bounded EAN collection claims.
-- The batch remains domain-fair and deterministic, but hash ordering interleaves
-- platforms instead of exhausting the first platform alphabetically.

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

  UPDATE private.ean_shadow_reference_captures AS capture
  SET status = 'pending',
      lease_token = NULL,
      lease_until = NULL,
      next_attempt_at = v_now,
      updated_at = v_now
  WHERE capture.status = 'processing'
    AND capture.lease_until < v_now
    AND capture.attempts < 2;

  UPDATE private.ean_shadow_reference_captures AS capture
  SET status = 'failed',
      lease_token = NULL,
      lease_until = NULL,
      last_error_code = coalesce(capture.last_error_code, 'lease_expired'),
      updated_at = v_now
  WHERE capture.status = 'processing'
    AND capture.lease_until < v_now
    AND capture.attempts >= 2;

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
      md5('ean-shadow-claim-platform-fair-v2|' || capture.normalized_url),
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

COMMENT ON FUNCTION public.claim_ean_reference_shadow_jobs(integer, integer) IS
  'Claims at most five EAN shadow captures from distinct root domains, using deterministic platform-interleaving hash order, active leases, advisory locks and domain cooldowns.';
