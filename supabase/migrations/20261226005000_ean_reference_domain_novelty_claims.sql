-- Strict deterministic round-robin across eligible platforms.
-- A global hash order is deterministic but can still cluster a five-job batch
-- on one platform by chance. Round-robin gives each eligible platform one
-- opportunity per pass while preserving one URL per root domain and SKIP LOCKED.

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
  v_platform record;
  v_job private.ean_shadow_reference_captures%ROWTYPE;
  v_claimed_domains text[] := ARRAY[]::text[];
  v_claimed_count integer := 0;
  v_round_claimed integer := 0;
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

  -- Each pass takes at most one URL per platform. If fewer platforms than
  -- requested batch slots are eligible, subsequent passes fill the remainder.
  WHILE v_claimed_count < p_batch_size LOOP
    v_round_claimed := 0;

    FOR v_platform IN
      SELECT eligible_platform.reference_platform
      FROM (
        SELECT DISTINCT capture.reference_platform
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
      ) eligible_platform
      ORDER BY
        md5('ean-shadow-platform-round-robin-v1|' || eligible_platform.reference_platform),
        eligible_platform.reference_platform
    LOOP
      EXIT WHEN v_claimed_count >= p_batch_size;

      SELECT capture.id, capture.reference_domain
      INTO v_candidate
      FROM private.ean_shadow_reference_captures capture
      WHERE capture.reference_platform = v_platform.reference_platform
        AND capture.status = 'pending'
        AND capture.next_attempt_at <= v_now
        AND capture.attempts < 2
        AND NOT (capture.reference_domain = ANY(v_claimed_domains))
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
      -- Prefer a root domain with no prior capture attempt in this campaign.
      -- Only revisit an observed domain after this platform has no eligible
      -- never-attempted domain left; retry limits/cooldowns still apply below.
      ORDER BY
        CASE WHEN EXISTS (
          SELECT 1
          FROM private.ean_shadow_reference_captures prior
          WHERE prior.reference_domain = capture.reference_domain
            AND prior.last_attempt_at IS NOT NULL
        ) THEN 1 ELSE 0 END,
        md5('ean-shadow-platform-round-robin-v1|' || capture.normalized_url),
        capture.id
      LIMIT 1
      FOR UPDATE OF capture SKIP LOCKED;

      IF NOT FOUND THEN
        CONTINUE;
      END IF;

      -- Serialize concurrent claims for the same root domain until commit.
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
      v_round_claimed := v_round_claimed + 1;
    END LOOP;

    -- No eligible row could be locked on any platform; stop rather than spin.
    IF v_round_claimed = 0 THEN
      EXIT;
    END IF;
  END LOOP;
END;
$function$;

COMMENT ON FUNCTION public.claim_ean_reference_shadow_jobs(integer, integer) IS
  'Claims up to five EAN shadow captures using deterministic platform round-robin, prioritizing never-attempted root domains within each platform before repeat URLs. Takes at most one per eligible platform per pass, never reuses root domains within a batch, uses SKIP LOCKED/advisory domain locks, and preserves lease/retry/domain cooldowns.';
