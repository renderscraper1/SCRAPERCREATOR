-- Read-only per-domain extraction health for operational diagnosis.
-- This view does not change queue behavior, retry policy, or extraction precedence.

CREATE OR REPLACE VIEW private.site_extraction_health AS
WITH recent_runs AS (
  SELECT
    lower(btrim(domain)) AS domain,
    status,
    NULLIF(lower(btrim(error_code)), '') AS error_code,
    duration_ms,
    COALESCE(ai_used, false) AS ai_used,
    created_at
  FROM public.product_extraction_runs
  WHERE created_at >= now() - interval '24 hours'
    AND NULLIF(btrim(domain), '') IS NOT NULL
)
SELECT
  domain,

  count(*) AS attempts_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour'
  ) AS attempts_1h,

  count(*) FILTER (WHERE status = 'complete') AS complete_24h,
  count(*) FILTER (WHERE status = 'partial') AS partial_24h,
  count(*) FILTER (WHERE status = 'failed') AS failed_24h,

  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND status = 'complete'
  ) AS complete_1h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND status = 'partial'
  ) AS partial_1h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND status = 'failed'
  ) AS failed_1h,

  round(
    100.0 * count(*) FILTER (
      WHERE created_at >= now() - interval '1 hour' AND status = 'complete'
    ) / NULLIF(count(*) FILTER (
      WHERE created_at >= now() - interval '1 hour'
    ), 0),
    1
  ) AS complete_rate_pct_1h,
  round(
    100.0 * count(*) FILTER (
      WHERE status = 'complete'
    ) / NULLIF(count(*), 0),
    1
  ) AS complete_rate_pct_24h,

  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'http_403'
  ) AS http_403_1h,
  count(*) FILTER (
    WHERE error_code = 'http_403'
  ) AS http_403_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'empty_response'
  ) AS empty_response_1h,
  count(*) FILTER (
    WHERE error_code = 'empty_response'
  ) AS empty_response_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'fetch_timeout'
  ) AS fetch_timeout_1h,
  count(*) FILTER (
    WHERE error_code = 'fetch_timeout'
  ) AS fetch_timeout_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'http_404'
  ) AS http_404_1h,
  count(*) FILTER (
    WHERE error_code = 'http_404'
  ) AS http_404_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'http_500'
  ) AS http_500_1h,
  count(*) FILTER (
    WHERE error_code = 'http_500'
  ) AS http_500_24h,

  count(*) FILTER (WHERE ai_used) AS ai_attempts_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND ai_used
  ) AS ai_attempts_1h,

  round(avg(duration_ms)) AS avg_duration_ms_24h,
  round(
    percentile_cont(0.95) WITHIN GROUP (ORDER BY duration_ms)::numeric
  ) AS p95_duration_ms_24h,
  round(avg(duration_ms) FILTER (
    WHERE created_at >= now() - interval '1 hour'
  )) AS avg_duration_ms_1h,

  max(created_at) AS last_attempt_at,
  max(created_at) FILTER (WHERE status = 'complete') AS last_complete_at,
  max(created_at) FILTER (WHERE status = 'partial') AS last_partial_at,
  max(created_at) FILTER (WHERE status = 'failed') AS last_failed_at,
  max(created_at) FILTER (WHERE error_code IS NOT NULL) AS last_error_at,
  array_remove(array_agg(DISTINCT error_code), NULL) AS error_codes_24h
FROM recent_runs
GROUP BY domain;

COMMENT ON VIEW private.site_extraction_health IS
  'Read-only, per-domain extraction health over the last 1h and 24h. Diagnostic only; does not pause domains, retry jobs, bypass site access controls, or alter extractor precedence.';

REVOKE ALL ON TABLE private.site_extraction_health FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.site_extraction_health TO service_role;
