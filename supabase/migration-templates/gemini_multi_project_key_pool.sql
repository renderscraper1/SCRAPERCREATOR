SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

CREATE SCHEMA IF NOT EXISTS private AUTHORIZATION postgres;
GRANT USAGE ON SCHEMA private TO service_role;

CREATE TABLE IF NOT EXISTS private.gemini_project_quota_state (
  quota_project_id text NOT NULL,
  project_label text NOT NULL,
  model text NOT NULL,
  rpm_limit integer NOT NULL DEFAULT 0 CHECK (rpm_limit >= 0),
  tpm_limit bigint NOT NULL DEFAULT 0 CHECK (tpm_limit >= 0),
  rpd_limit integer NOT NULL DEFAULT 0 CHECK (rpd_limit >= 0),
  daily_input_token_limit bigint NOT NULL DEFAULT 80000 CHECK (daily_input_token_limit > 0),
  daily_output_token_limit bigint NOT NULL DEFAULT 10000 CHECK (daily_output_token_limit > 0),
  usage_day date NOT NULL,
  requests_today integer NOT NULL DEFAULT 0,
  input_tokens_today bigint NOT NULL DEFAULT 0,
  output_tokens_today bigint NOT NULL DEFAULT 0,
  minute_bucket timestamptz NOT NULL,
  requests_this_minute integer NOT NULL DEFAULT 0,
  input_tokens_this_minute bigint NOT NULL DEFAULT 0,
  cooldown_until timestamptz,
  cooldown_reason text,
  last_requested_at timestamptz,
  last_success_at timestamptz,
  last_error_at timestamptz,
  last_http_status integer,
  last_error_code text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (quota_project_id, model)
);

ALTER TABLE private.gemini_project_quota_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.gemini_project_quota_state FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON private.gemini_project_quota_state TO service_role;

CREATE TABLE IF NOT EXISTS private.gemini_api_credential_state (
  credential_id text PRIMARY KEY,
  credential_label text NOT NULL,
  quota_project_id text NOT NULL,
  enabled boolean NOT NULL DEFAULT true,
  disabled_until timestamptz,
  disable_reason text,
  requests_total bigint NOT NULL DEFAULT 0,
  successes_total bigint NOT NULL DEFAULT 0,
  failures_total bigint NOT NULL DEFAULT 0,
  input_tokens_total bigint NOT NULL DEFAULT 0,
  output_tokens_total bigint NOT NULL DEFAULT 0,
  last_used_at timestamptz,
  last_success_at timestamptz,
  last_http_status integer,
  last_error_code text,
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE private.gemini_api_credential_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.gemini_api_credential_state FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON private.gemini_api_credential_state TO service_role;

CREATE TABLE IF NOT EXISTS private.gemini_api_usage_events (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  credential_id text NOT NULL,
  credential_label text NOT NULL,
  quota_project_id text NOT NULL,
  model text NOT NULL,
  outcome text NOT NULL,
  http_status integer,
  input_tokens integer NOT NULL DEFAULT 0,
  output_tokens integer NOT NULL DEFAULT 0,
  reserved_input_tokens integer NOT NULL DEFAULT 0,
  reserved_output_tokens integer NOT NULL DEFAULT 0,
  error_code text,
  retry_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS gemini_api_usage_events_created_idx
  ON private.gemini_api_usage_events (created_at DESC);
CREATE INDEX IF NOT EXISTS gemini_api_usage_events_project_created_idx
  ON private.gemini_api_usage_events (quota_project_id, created_at DESC);
CREATE INDEX IF NOT EXISTS gemini_api_usage_events_credential_created_idx
  ON private.gemini_api_usage_events (credential_id, created_at DESC);

ALTER TABLE private.gemini_api_usage_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.gemini_api_usage_events FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON private.gemini_api_usage_events TO service_role;
GRANT USAGE, SELECT ON SEQUENCE private.gemini_api_usage_events_id_seq TO service_role;

CREATE OR REPLACE FUNCTION public.reserve_gemini_project_budget(
  p_project_id text,
  p_project_label text,
  p_credential_id text,
  p_credential_label text,
  p_model text,
  p_input_tokens integer,
  p_output_tokens integer,
  p_daily_input_budget bigint,
  p_daily_output_budget bigint,
  p_rpm_limit integer,
  p_tpm_limit bigint,
  p_rpd_limit integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_now timestamptz := clock_timestamp();
  v_day date;
  v_next_reset timestamptz;
  v_state private.gemini_project_quota_state%ROWTYPE;
  v_credential private.gemini_api_credential_state%ROWTYPE;
  v_reason text;
  v_retry_at timestamptz;
BEGIN
  IF nullif(btrim(p_project_id), '') IS NULL
     OR nullif(btrim(p_credential_id), '') IS NULL
     OR nullif(btrim(p_model), '') IS NULL
     OR p_input_tokens <= 0 OR p_output_tokens <= 0
     OR p_daily_input_budget <= 0 OR p_daily_output_budget <= 0
     OR p_rpm_limit < 0 OR p_tpm_limit < 0 OR p_rpd_limit < 0 THEN
    RETURN jsonb_build_object('allowed', false, 'reason', 'invalid_reservation');
  END IF;

  v_day := (v_now AT TIME ZONE 'America/Los_Angeles')::date;
  v_next_reset := ((v_day + 1)::timestamp AT TIME ZONE 'America/Los_Angeles');

  INSERT INTO private.gemini_project_quota_state (
    quota_project_id, project_label, model, rpm_limit, tpm_limit, rpd_limit,
    daily_input_token_limit, daily_output_token_limit, usage_day, minute_bucket
  ) VALUES (
    p_project_id, coalesce(nullif(p_project_label, ''), p_project_id), p_model,
    p_rpm_limit, p_tpm_limit, p_rpd_limit,
    p_daily_input_budget, p_daily_output_budget, v_day,
    date_trunc('minute', v_now)
  )
  ON CONFLICT (quota_project_id, model) DO UPDATE SET
    project_label = excluded.project_label,
    model = excluded.model,
    rpm_limit = excluded.rpm_limit,
    tpm_limit = excluded.tpm_limit,
    rpd_limit = excluded.rpd_limit,
    daily_input_token_limit = excluded.daily_input_token_limit,
    daily_output_token_limit = excluded.daily_output_token_limit,
    updated_at = v_now;

  INSERT INTO private.gemini_api_credential_state (
    credential_id, credential_label, quota_project_id
  ) VALUES (
    p_credential_id, coalesce(nullif(p_credential_label, ''), p_credential_id), p_project_id
  )
  ON CONFLICT (credential_id) DO UPDATE SET
    credential_label = excluded.credential_label,
    quota_project_id = excluded.quota_project_id,
    updated_at = v_now;

  SELECT * INTO v_state
  FROM private.gemini_project_quota_state
  WHERE quota_project_id = p_project_id AND model = p_model
  FOR UPDATE;

  SELECT * INTO v_credential
  FROM private.gemini_api_credential_state
  WHERE credential_id = p_credential_id
  FOR UPDATE;

  IF v_state.usage_day <> v_day THEN
    UPDATE private.gemini_project_quota_state
    SET usage_day = v_day,
        requests_today = 0,
        input_tokens_today = 0,
        output_tokens_today = 0,
        cooldown_until = CASE
          WHEN cooldown_until <= v_now THEN NULL
          ELSE cooldown_until
        END,
        cooldown_reason = CASE
          WHEN cooldown_until <= v_now THEN NULL
          ELSE cooldown_reason
        END,
        updated_at = v_now
    WHERE quota_project_id = p_project_id AND model = p_model
    RETURNING * INTO v_state;
  END IF;

  IF v_state.minute_bucket <> date_trunc('minute', v_now) THEN
    UPDATE private.gemini_project_quota_state
    SET minute_bucket = date_trunc('minute', v_now),
        requests_this_minute = 0,
        input_tokens_this_minute = 0,
        updated_at = v_now
    WHERE quota_project_id = p_project_id AND model = p_model
    RETURNING * INTO v_state;
  END IF;

  IF v_credential.disabled_until IS NOT NULL AND v_credential.disabled_until > v_now THEN
    RETURN jsonb_build_object(
      'allowed', false, 'reason', 'credential_cooldown',
      'retry_at', v_credential.disabled_until, 'project_id', p_project_id
    );
  END IF;

  IF v_state.cooldown_until IS NOT NULL AND v_state.cooldown_until > v_now THEN
    RETURN jsonb_build_object(
      'allowed', false, 'reason', coalesce(v_state.cooldown_reason, 'project_cooldown'),
      'retry_at', v_state.cooldown_until, 'project_id', p_project_id
    );
  END IF;

  IF v_state.rpd_limit > 0 AND v_state.requests_today >= v_state.rpd_limit THEN
    v_reason := 'requests_per_day_limit';
    v_retry_at := v_next_reset;
  ELSIF v_state.daily_input_token_limit > 0
        AND v_state.input_tokens_today + p_input_tokens > v_state.daily_input_token_limit THEN
    v_reason := 'daily_input_token_budget';
    v_retry_at := v_next_reset;
  ELSIF v_state.daily_output_token_limit > 0
        AND v_state.output_tokens_today + p_output_tokens > v_state.daily_output_token_limit THEN
    v_reason := 'daily_output_token_budget';
    v_retry_at := v_next_reset;
  ELSIF v_state.rpm_limit > 0 AND v_state.requests_this_minute >= v_state.rpm_limit THEN
    v_reason := 'requests_per_minute_limit';
    v_retry_at := date_trunc('minute', v_now) + interval '1 minute';
  ELSIF v_state.tpm_limit > 0
        AND v_state.input_tokens_this_minute + p_input_tokens > v_state.tpm_limit THEN
    v_reason := 'tokens_per_minute_limit';
    v_retry_at := date_trunc('minute', v_now) + interval '1 minute';
  END IF;

  IF v_reason IS NOT NULL THEN
    UPDATE private.gemini_project_quota_state
    SET cooldown_until = greatest(coalesce(cooldown_until, '-infinity'::timestamptz), v_retry_at),
        cooldown_reason = v_reason,
        updated_at = v_now
    WHERE quota_project_id = p_project_id AND model = p_model;
    RETURN jsonb_build_object(
      'allowed', false, 'reason', v_reason,
      'retry_at', v_retry_at, 'project_id', p_project_id
    );
  END IF;

  UPDATE private.gemini_project_quota_state
  SET requests_today = requests_today + 1,
      input_tokens_today = input_tokens_today + p_input_tokens,
      output_tokens_today = output_tokens_today + p_output_tokens,
      requests_this_minute = requests_this_minute + 1,
      input_tokens_this_minute = input_tokens_this_minute + p_input_tokens,
      last_requested_at = v_now,
      updated_at = v_now
  WHERE quota_project_id = p_project_id AND model = p_model;

  UPDATE private.gemini_api_credential_state
  SET requests_total = requests_total + 1,
      last_used_at = v_now,
      updated_at = v_now
  WHERE credential_id = p_credential_id;

  RETURN jsonb_build_object(
    'allowed', true, 'project_id', p_project_id,
    'credential_id', p_credential_id,
    'reserved_input_tokens', p_input_tokens,
    'reserved_output_tokens', p_output_tokens,
    'usage_day', v_day,
    'daily_reset_at', v_next_reset
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_gemini_api_usage(
  p_project_id text,
  p_credential_id text,
  p_credential_label text,
  p_model text,
  p_outcome text,
  p_http_status integer,
  p_input_tokens integer,
  p_output_tokens integer,
  p_reserved_input_tokens integer,
  p_reserved_output_tokens integer,
  p_error_code text,
  p_cooldown_seconds integer,
  p_credential_cooldown_seconds integer
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_now timestamptz := clock_timestamp();
  v_day date := (clock_timestamp() AT TIME ZONE 'America/Los_Angeles')::date;
  v_cooldown_seconds integer := greatest(0, least(coalesce(p_cooldown_seconds, 0), 90000));
  v_credential_cooldown integer := greatest(0, least(coalesce(p_credential_cooldown_seconds, 0), 604800));
BEGIN
  IF nullif(btrim(p_project_id), '') IS NULL OR nullif(btrim(p_credential_id), '') IS NULL THEN
    RETURN;
  END IF;

  UPDATE private.gemini_project_quota_state
  SET input_tokens_today = greatest(0, input_tokens_today - greatest(0,coalesce(p_reserved_input_tokens,0)) + greatest(0,coalesce(p_input_tokens,0))),
      output_tokens_today = greatest(0, output_tokens_today - greatest(0,coalesce(p_reserved_output_tokens,0)) + greatest(0,coalesce(p_output_tokens,0))),
      input_tokens_this_minute = CASE
        WHEN minute_bucket = date_trunc('minute', v_now)
          THEN greatest(0, input_tokens_this_minute - greatest(0,coalesce(p_reserved_input_tokens,0)) + greatest(0,coalesce(p_input_tokens,0)))
        ELSE input_tokens_this_minute
      END,
      last_http_status = p_http_status,
      last_error_code = p_error_code,
      last_success_at = CASE WHEN p_outcome = 'success' THEN v_now ELSE last_success_at END,
      last_error_at = CASE WHEN p_outcome <> 'success' THEN v_now ELSE last_error_at END,
      cooldown_until = CASE
        WHEN v_cooldown_seconds > 0 THEN greatest(coalesce(cooldown_until, '-infinity'::timestamptz), v_now + make_interval(secs => v_cooldown_seconds))
        WHEN cooldown_until <= v_now THEN NULL
        ELSE cooldown_until
      END,
      cooldown_reason = CASE
        WHEN v_cooldown_seconds > 0 THEN coalesce(p_error_code, p_outcome)
        WHEN cooldown_until <= v_now THEN NULL
        ELSE cooldown_reason
      END,
      updated_at = v_now
  WHERE quota_project_id = p_project_id AND model = p_model
    AND usage_day = v_day;

  UPDATE private.gemini_api_credential_state
  SET successes_total = successes_total + CASE WHEN p_outcome = 'success' THEN 1 ELSE 0 END,
      failures_total = failures_total + CASE WHEN p_outcome = 'success' THEN 0 ELSE 1 END,
      input_tokens_total = input_tokens_total + greatest(0,coalesce(p_input_tokens,0)),
      output_tokens_total = output_tokens_total + greatest(0,coalesce(p_output_tokens,0)),
      last_http_status = p_http_status,
      last_error_code = p_error_code,
      last_success_at = CASE WHEN p_outcome = 'success' THEN v_now ELSE last_success_at END,
      disabled_until = CASE
        WHEN v_credential_cooldown > 0 THEN greatest(coalesce(disabled_until, '-infinity'::timestamptz), v_now + make_interval(secs => v_credential_cooldown))
        WHEN disabled_until <= v_now THEN NULL
        ELSE disabled_until
      END,
      disable_reason = CASE
        WHEN v_credential_cooldown > 0 THEN coalesce(p_error_code, 'credential_error')
        WHEN disabled_until <= v_now THEN NULL
        ELSE disable_reason
      END,
      updated_at = v_now
  WHERE credential_id = p_credential_id;

  INSERT INTO private.gemini_api_usage_events (
    credential_id, credential_label, quota_project_id, model, outcome, http_status,
    input_tokens, output_tokens, reserved_input_tokens, reserved_output_tokens,
    error_code, retry_at, created_at
  ) VALUES (
    p_credential_id, coalesce(nullif(p_credential_label,''),p_credential_id),
    p_project_id, coalesce(nullif(p_model,''),'unknown'),
    coalesce(nullif(p_outcome,''),'unknown'), p_http_status,
    greatest(0,coalesce(p_input_tokens,0)), greatest(0,coalesce(p_output_tokens,0)),
    greatest(0,coalesce(p_reserved_input_tokens,0)), greatest(0,coalesce(p_reserved_output_tokens,0)),
    p_error_code,
    CASE WHEN v_cooldown_seconds > 0 OR v_credential_cooldown > 0
      THEN v_now + make_interval(secs => greatest(v_cooldown_seconds,v_credential_cooldown))
      ELSE NULL END,
    v_now
  );
END;
$function$;

CREATE OR REPLACE VIEW private.gemini_api_usage_dashboard AS
SELECT
  p.quota_project_id,
  p.project_label,
  p.model,
  p.rpm_limit,
  p.tpm_limit,
  p.rpd_limit,
  p.daily_input_token_limit,
  p.daily_output_token_limit,
  p.usage_day,
  p.requests_today,
  p.input_tokens_today,
  p.output_tokens_today,
  p.requests_this_minute,
  p.input_tokens_this_minute,
  p.cooldown_until,
  p.cooldown_reason,
  p.last_requested_at,
  p.last_success_at,
  p.last_http_status,
  p.last_error_code,
  p.updated_at,
  coalesce(c.credentials, '[]'::jsonb) AS credentials
FROM private.gemini_project_quota_state p
LEFT JOIN LATERAL (
  SELECT jsonb_agg(jsonb_build_object(
    'credential_id', s.credential_id,
    'credential_label', s.credential_label,
    'enabled', s.enabled,
    'disabled_until', s.disabled_until,
    'disable_reason', s.disable_reason,
    'requests_total', s.requests_total,
    'successes_total', s.successes_total,
    'failures_total', s.failures_total,
    'input_tokens_total', s.input_tokens_total,
    'output_tokens_total', s.output_tokens_total,
    'last_used_at', s.last_used_at,
    'last_success_at', s.last_success_at,
    'last_http_status', s.last_http_status,
    'last_error_code', s.last_error_code
  ) ORDER BY s.credential_id) AS credentials
  FROM private.gemini_api_credential_state s
  WHERE s.quota_project_id = p.quota_project_id
) c ON true;

ALTER VIEW private.gemini_api_usage_dashboard SET (security_invoker = true);
REVOKE ALL ON private.gemini_api_usage_dashboard FROM PUBLIC, anon, authenticated;
GRANT SELECT ON private.gemini_api_usage_dashboard TO service_role;

REVOKE ALL ON FUNCTION public.reserve_gemini_project_budget(text,text,text,text,text,integer,integer,bigint,bigint,integer,bigint,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_gemini_project_budget(text,text,text,text,text,integer,integer,bigint,bigint,integer,bigint,integer) TO service_role;
REVOKE ALL ON FUNCTION public.record_gemini_api_usage(text,text,text,text,text,integer,integer,integer,integer,integer,text,integer,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_gemini_api_usage(text,text,text,text,text,integer,integer,integer,integer,integer,text,integer,integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;
