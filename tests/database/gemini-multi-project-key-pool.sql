-- Project-scoped quotas, shared credentials, per-key cooldown and telemetry.
DELETE FROM private.gemini_api_usage_events WHERE quota_project_id LIKE 'test-gemini-%';
DELETE FROM private.gemini_api_credential_state WHERE quota_project_id LIKE 'test-gemini-%';
DELETE FROM private.gemini_project_quota_state WHERE quota_project_id LIKE 'test-gemini-%';

DO $test$
DECLARE
  result jsonb;
  state_row private.gemini_project_quota_state%ROWTYPE;
  same_project_rejected boolean;
  key_cooldown_rejected boolean;
BEGIN
  -- Separate API keys attached to the same Google project share its daily RPD.
  result := public.reserve_gemini_project_budget(
    'test-gemini-project-shared','Shared project','test-key-a','Key A','gemini-test-model',
    512,180,80000,10000,0,0,1
  );
  IF result->>'allowed' <> 'true' THEN
    RAISE EXCEPTION 'first shared-project request should be reserved: %', result;
  END IF;

  PERFORM public.record_gemini_api_usage(
    'test-gemini-project-shared','test-key-a','Key A','gemini-test-model',
    'success',200,300,40,512,180,NULL,0,0
  );

  result := public.reserve_gemini_project_budget(
    'test-gemini-project-shared','Shared project','test-key-b','Key B','gemini-test-model',
    512,180,80000,10000,0,0,1
  );
  same_project_rejected := result->>'allowed' = 'false'
    AND result->>'reason' = 'requests_per_day_limit';
  IF NOT same_project_rejected THEN
    RAISE EXCEPTION 'a second key must not bypass the same project RPD: %', result;
  END IF;

  -- A distinct Google project has an independent quota window.
  result := public.reserve_gemini_project_budget(
    'test-gemini-project-independent','Independent project','test-key-c','Key C','gemini-test-model',
    512,180,80000,10000,0,0,1
  );
  IF result->>'allowed' <> 'true' THEN
    RAISE EXCEPTION 'a separate project must have independent capacity: %', result;
  END IF;

  -- An invalid key is cooled down individually; another key in that same
  -- project can still consume the remaining project quota.
  result := public.reserve_gemini_project_budget(
    'test-gemini-project-credential','Credential project','test-key-invalid','Invalid key','gemini-test-model',
    512,180,80000,10000,0,0,0
  );
  IF result->>'allowed' <> 'true' THEN
    RAISE EXCEPTION 'credential cooldown fixture reservation failed: %', result;
  END IF;

  PERFORM public.record_gemini_api_usage(
    'test-gemini-project-credential','test-key-invalid','Invalid key','gemini-test-model',
    'credential_error',403,0,0,512,180,'gemini_permission_denied',0,3600
  );

  result := public.reserve_gemini_project_budget(
    'test-gemini-project-credential','Credential project','test-key-invalid','Invalid key','gemini-test-model',
    512,180,80000,10000,0,0,0
  );
  key_cooldown_rejected := result->>'allowed' = 'false'
    AND result->>'reason' = 'credential_cooldown';
  IF NOT key_cooldown_rejected THEN
    RAISE EXCEPTION 'disabled credential should be skipped until its cooldown expires: %', result;
  END IF;

  result := public.reserve_gemini_project_budget(
    'test-gemini-project-credential','Credential project','test-key-backup','Backup key','gemini-test-model',
    512,180,80000,10000,0,0,0
  );
  IF result->>'allowed' <> 'true' THEN
    RAISE EXCEPTION 'backup key for the same project should remain usable: %', result;
  END IF;

  -- RPM is shared at project+model scope, while another model gets a distinct
  -- quota row because Google publishes model-specific rate limits.
  result := public.reserve_gemini_project_budget(
    'test-gemini-project-models','Model project','test-key-model','Model key','gemini-model-one',
    512,180,80000,10000,1,10000,0
  );
  IF result->>'allowed' <> 'true' THEN
    RAISE EXCEPTION 'first model request should be reserved: %', result;
  END IF;

  result := public.reserve_gemini_project_budget(
    'test-gemini-project-models','Model project','test-key-model-2','Model key 2','gemini-model-one',
    512,180,80000,10000,1,10000,0
  );
  IF result->>'allowed' <> 'false' OR result->>'reason' <> 'requests_per_minute_limit' THEN
    RAISE EXCEPTION 'RPM must be enforced across keys in the same project/model: %', result;
  END IF;

  result := public.reserve_gemini_project_budget(
    'test-gemini-project-models','Model project','test-key-model','Model key','gemini-model-two',
    512,180,80000,10000,1,10000,0
  );
  IF result->>'allowed' <> 'true' THEN
    RAISE EXCEPTION 'a different model should have its own model quota bucket: %', result;
  END IF;

  -- The configured daily token budget uses actual response usage, not only the
  -- conservative reservation. It also rolls over on Los Angeles calendar date.
  UPDATE private.gemini_project_quota_state
  SET usage_day = (now() AT TIME ZONE 'America/Los_Angeles')::date - 1,
      requests_today = 0,
      input_tokens_today = 79000,
      output_tokens_today = 0,
      cooldown_until = NULL,
      cooldown_reason = NULL
  WHERE quota_project_id = 'test-gemini-project-independent'
    AND model = 'gemini-test-model';

  result := public.reserve_gemini_project_budget(
    'test-gemini-project-independent','Independent project','test-key-c','Key C','gemini-test-model',
    512,180,80000,10000,0,0,0
  );
  IF result->>'allowed' <> 'true' THEN
    RAISE EXCEPTION 'daily state should roll over at Pacific midnight: %', result;
  END IF;

  SELECT * INTO state_row
  FROM private.gemini_project_quota_state
  WHERE quota_project_id = 'test-gemini-project-shared'
    AND model = 'gemini-test-model';
  IF state_row.input_tokens_today <> 300 OR state_row.output_tokens_today <> 40 THEN
    RAISE EXCEPTION 'reserved tokens should reconcile to actual usage; got input %, output %',
      state_row.input_tokens_today, state_row.output_tokens_today;
  END IF;

  IF (SELECT count(*) FROM private.gemini_api_usage_events
      WHERE quota_project_id = 'test-gemini-project-shared'
        AND credential_id = 'test-key-a') <> 1 THEN
    RAISE EXCEPTION 'one telemetry event should exist for the completed API attempt';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM private.gemini_api_usage_dashboard
    WHERE quota_project_id = 'test-gemini-project-shared'
      AND model = 'gemini-test-model'
  ) THEN
    RAISE EXCEPTION 'private Gemini usage dashboard view should expose project/model counters';
  END IF;
END;
$test$;

DELETE FROM private.gemini_api_usage_events WHERE quota_project_id LIKE 'test-gemini-%';
DELETE FROM private.gemini_api_credential_state WHERE quota_project_id LIKE 'test-gemini-%';
DELETE FROM private.gemini_project_quota_state WHERE quota_project_id LIKE 'test-gemini-%';

SELECT 'Gemini project sharing, independent project quotas, key cooldown, model-specific limits and usage telemetry passed' AS result;
