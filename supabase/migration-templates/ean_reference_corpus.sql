-- Independent ground-truth EAN corpus schema and shadow-trial evaluation.
-- The 5,467 reference rows are loaded by three bounded seed migrations so each stays below the Supabase migration payload limit.
-- Additive/read-only: no product, extraction, queue, cron, worker or precedence rows are modified.
-- Source: Git blob 44d430eccac54ee11b61931f24de1aca5647ca00, updated 2026-12-18T06:37:17.590435+00:00.

CREATE SCHEMA IF NOT EXISTS private;
GRANT USAGE ON SCHEMA private TO service_role;

CREATE OR REPLACE FUNCTION private.is_valid_reference_gtin(p_value text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SET search_path TO pg_catalog
AS $function$
DECLARE
  v_code text := regexp_replace(coalesce(p_value,''), '[^0-9]', '', 'g');
  v_len integer;
  v_sum integer := 0;
  v_i integer;
  v_weight integer;
BEGIN
  IF v_code !~ '^(?:[0-9]{8}|[0-9]{12}|[0-9]{13}|[0-9]{14})$' THEN
    RETURN false;
  END IF;
  v_len := char_length(v_code);
  FOR v_i IN 1..(v_len - 1) LOOP
    v_weight := CASE WHEN mod(v_len - v_i, 2) = 1 THEN 3 ELSE 1 END;
    v_sum := v_sum + substring(v_code FROM v_i FOR 1)::integer * v_weight;
  END LOOP;
  RETURN mod(10 - mod(v_sum, 10), 10) = right(v_code, 1)::integer;
END;
$function$;

CREATE TABLE IF NOT EXISTS private.ean_reference_corpus_sources (
  source_blob_sha text PRIMARY KEY CHECK (source_blob_sha ~ '^[0-9a-f]{40}$'),
  source_updated_at timestamptz NOT NULL,
  reference_rows integer NOT NULL CHECK (reference_rows > 0),
  distinct_domains integer NOT NULL CHECK (distinct_domains > 0),
  imported_at timestamptz NOT NULL DEFAULT now(),
  is_current boolean NOT NULL DEFAULT false
);

CREATE UNIQUE INDEX IF NOT EXISTS ean_reference_corpus_one_current_source_idx
  ON private.ean_reference_corpus_sources ((is_current))
  WHERE is_current = true;

CREATE TABLE IF NOT EXISTS private.ean_reference_corpus (
  source_blob_sha text NOT NULL REFERENCES private.ean_reference_corpus_sources(source_blob_sha) ON DELETE RESTRICT,
  normalized_url text NOT NULL,
  reference_url text NOT NULL,
  reference_domain text NOT NULL,
  reference_ean text NOT NULL CHECK (private.is_valid_reference_gtin(reference_ean)),
  reference_platform text NOT NULL DEFAULT 'unknown',
  PRIMARY KEY (source_blob_sha, normalized_url)
);

CREATE INDEX IF NOT EXISTS ean_reference_corpus_domain_platform_idx
  ON private.ean_reference_corpus (source_blob_sha, reference_domain, reference_platform);

REVOKE ALL ON FUNCTION private.is_valid_reference_gtin(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.is_valid_reference_gtin(text) TO service_role;

-- Retain prior corpus versions. Exactly one source is current for the evaluation views.
UPDATE private.ean_reference_corpus_sources
SET is_current = false
WHERE source_blob_sha <> '44d430eccac54ee11b61931f24de1aca5647ca00' AND is_current = true;

INSERT INTO private.ean_reference_corpus_sources(
  source_blob_sha, source_updated_at, reference_rows, distinct_domains, is_current
)
VALUES (
  '44d430eccac54ee11b61931f24de1aca5647ca00', '2026-12-18T06:37:17.590435+00:00', 5467, 992, true
)
ON CONFLICT (source_blob_sha) DO UPDATE SET
  source_updated_at = EXCLUDED.source_updated_at,
  reference_rows = EXCLUDED.reference_rows,
  distinct_domains = EXCLUDED.distinct_domains,
  is_current = true;

-- Reference rows are imported by the following bounded seed migrations.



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
  'Exact URL matches between the current independent GTIN reference corpus and sampled shadow extraction records. Checksum validity is not product identity proof.';

CREATE OR REPLACE VIEW private.ean_shadow_ground_truth_method_stats
WITH (security_invoker = true)
AS
WITH pages AS (
  SELECT
    reference_pages.*,
    lpad(reference_ean, 14, '0') AS reference_gtin_key,
    mod(abs(hashtext(
      'ean-ground-truth-product-v1|' || reference_domain || '|' || lpad(reference_ean, 14, '0')
    )::bigint), 10000) < 2000 AS product_holdout,
    mod(abs(hashtext(
      'ean-ground-truth-domain-v1|' || reference_domain
    )::bigint), 10000) < 2000 AS domain_holdout
  FROM private.ean_shadow_ground_truth_pages reference_pages
),
domain_partitioned AS (
  SELECT
    pages.*,
    EXISTS (
      SELECT 1
      FROM pages training
      WHERE NOT training.domain_holdout
        AND training.reference_gtin_key = pages.reference_gtin_key
    ) AS gtin_present_in_training_domain
  FROM pages
),
scoped_pages AS (
  SELECT
    'domain'::text AS scope,
    reference_domain AS scope_key,
    'same_domain_gtin_disjoint_product_split'::text AS split_policy,
    CASE WHEN product_holdout THEN 'holdout' ELSE 'train' END::text AS partition_name,
    domain_partitioned.*
  FROM domain_partitioned
  UNION ALL
  SELECT
    'platform'::text AS scope,
    reference_platform AS scope_key,
    'unseen_domain_and_gtin_disjoint'::text AS split_policy,
    CASE
      WHEN NOT domain_holdout THEN 'train'
      WHEN gtin_present_in_training_domain THEN 'excluded_product_overlap'
      ELSE 'holdout'
    END::text AS partition_name,
    domain_partitioned.*
  FROM domain_partitioned
  UNION ALL
  SELECT
    'global'::text AS scope,
    'global'::text AS scope_key,
    'unseen_domain_and_gtin_disjoint'::text AS split_policy,
    CASE
      WHEN NOT domain_holdout THEN 'train'
      WHEN gtin_present_in_training_domain THEN 'excluded_product_overlap'
      ELSE 'holdout'
    END::text AS partition_name,
    domain_partitioned.*
  FROM domain_partitioned
),
trial_rows AS (
  SELECT
    scoped.scope,
    scoped.scope_key,
    scoped.split_policy,
    scoped.partition_name,
    scoped.source_blob_sha,
    scoped.normalized_url,
    scoped.reference_domain,
    scoped.reference_platform,
    scoped.reference_ean,
    scoped.extracted_ean,
    trial.value->>'strategy_id' AS strategy_id,
    coalesce(trial.value->>'strategy_kind', 'unknown') AS strategy_kind,
    CASE
      WHEN coalesce(trial.value->>'candidate_count', '') ~ '^[0-9]+$'
        THEN (trial.value->>'candidate_count')::integer
      ELSE 0
    END AS candidate_count,
    trial.value AS trial
  FROM scoped_pages scoped
  CROSS JOIN LATERAL jsonb_array_elements(
    CASE
      WHEN jsonb_typeof(scoped.ean_strategy_trials) = 'array'
        THEN scoped.ean_strategy_trials
      ELSE '[]'::jsonb
    END
  ) AS trial(value)
  WHERE trial.value->>'attempted' = 'true'
    AND nullif(trial.value->>'strategy_id', '') IS NOT NULL
),
candidate_metrics AS (
  SELECT
    trial_rows.*,
    coalesce(candidate.preview_count, 0) AS candidate_preview_count,
    coalesce(candidate.valid_gtin_preview_count, 0) AS valid_gtin_preview_count,
    coalesce(candidate.correct_gtin_preview_count, 0) AS correct_gtin_preview_count,
    coalesce(candidate.false_gtin_preview_count, 0) AS false_gtin_preview_count,
    (candidate_count <= coalesce(candidate.preview_count, 0)) AS candidate_preview_complete,
    (
      private.is_valid_reference_gtin(regexp_replace(coalesce(extracted_ean, ''), '[^0-9]', '', 'g'))
      AND lpad(regexp_replace(coalesce(extracted_ean, ''), '[^0-9]', '', 'g'), 14, '0')
          = lpad(reference_ean, 14, '0')
    ) AS baseline_exact_match
  FROM trial_rows
  LEFT JOIN LATERAL (
    SELECT
      count(*)::integer AS preview_count,
      count(*) FILTER (
        WHERE value->>'valid' = 'true'
          AND private.is_valid_reference_gtin(regexp_replace(coalesce(value->>'value', ''), '[^0-9]', '', 'g'))
      )::integer AS valid_gtin_preview_count,
      count(*) FILTER (
        WHERE value->>'valid' = 'true'
          AND private.is_valid_reference_gtin(regexp_replace(coalesce(value->>'value', ''), '[^0-9]', '', 'g'))
          AND lpad(regexp_replace(coalesce(value->>'value', ''), '[^0-9]', '', 'g'), 14, '0')
              = lpad(trial_rows.reference_ean, 14, '0')
      )::integer AS correct_gtin_preview_count,
      count(*) FILTER (
        WHERE value->>'valid' = 'true'
          AND private.is_valid_reference_gtin(regexp_replace(coalesce(value->>'value', ''), '[^0-9]', '', 'g'))
          AND lpad(regexp_replace(coalesce(value->>'value', ''), '[^0-9]', '', 'g'), 14, '0')
              <> lpad(trial_rows.reference_ean, 14, '0')
      )::integer AS false_gtin_preview_count
    FROM jsonb_array_elements(
      CASE
        WHEN jsonb_typeof(trial_rows.trial->'candidate_values') = 'array'
          THEN trial_rows.trial->'candidate_values'
        ELSE '[]'::jsonb
      END
    ) AS candidate_values(value)
  ) AS candidate ON true
),
aggregated AS (
  SELECT
    source_blob_sha,
    scope,
    scope_key,
    split_policy,
    partition_name,
    strategy_id,
    strategy_kind,
    count(*)::bigint AS attempts,
    count(DISTINCT normalized_url)::bigint AS sampled_products,
    count(DISTINCT reference_domain)::bigint AS distinct_domains,
    count(*) FILTER (WHERE candidate_count > 0)::bigint AS candidate_found_pages,
    count(*) FILTER (
      WHERE candidate_preview_complete AND valid_gtin_preview_count > 0
    )::bigint AS valid_candidate_pages,
    count(*) FILTER (
      WHERE candidate_preview_complete AND valid_gtin_preview_count > 0
    )::bigint AS scored_candidate_pages,
    count(*) FILTER (
      WHERE candidate_preview_complete AND correct_gtin_preview_count > 0
    )::bigint AS correct_candidate_pages,
    count(*) FILTER (
      WHERE candidate_preview_complete AND false_gtin_preview_count > 0
    )::bigint AS false_positive_pages,
    count(*) FILTER (WHERE NOT candidate_preview_complete)::bigint AS incomplete_candidate_preview_pages,
    coalesce(sum(valid_gtin_preview_count) FILTER (WHERE candidate_preview_complete), 0)::bigint AS valid_candidate_values,
    coalesce(sum(correct_gtin_preview_count) FILTER (WHERE candidate_preview_complete), 0)::bigint AS correct_candidate_values,
    coalesce(sum(false_gtin_preview_count) FILTER (WHERE candidate_preview_complete), 0)::bigint AS false_candidate_values,
    count(*) FILTER (WHERE baseline_exact_match)::bigint AS baseline_exact_pages
  FROM candidate_metrics
  GROUP BY source_blob_sha,scope,scope_key,split_policy,partition_name,strategy_id,strategy_kind
),
with_metrics AS (
  SELECT
    aggregated.*,
    round(correct_candidate_pages::numeric / nullif(scored_candidate_pages, 0), 4) AS candidate_page_precision,
    round(correct_candidate_pages::numeric / nullif(attempts, 0), 4) AS candidate_page_recall,
    round(valid_candidate_pages::numeric / nullif(attempts, 0), 4) AS candidate_page_coverage,
    round(correct_candidate_values::numeric / nullif(valid_candidate_values, 0), 4) AS candidate_value_precision,
    round(baseline_exact_pages::numeric / nullif(attempts, 0), 4) AS baseline_exact_page_rate,
    round(
      correct_candidate_pages::numeric / nullif(attempts, 0)
        - baseline_exact_pages::numeric / nullif(attempts, 0),
      4
    ) AS exact_page_improvement_over_baseline,
    CASE
      WHEN scored_candidate_pages = 0 THEN NULL
      ELSE round((
        (correct_candidate_pages::numeric / scored_candidate_pages)
        + (3.8416::numeric / (2 * scored_candidate_pages))
        - 1.96 * sqrt(
            ((correct_candidate_pages::numeric / scored_candidate_pages)
              * (1 - correct_candidate_pages::numeric / scored_candidate_pages)
              / scored_candidate_pages)
            + (3.8416::numeric / (4 * scored_candidate_pages * scored_candidate_pages))
          )
      ) / (1 + 3.8416::numeric / scored_candidate_pages), 4)
    END AS candidate_page_precision_wilson_lower_95
  FROM aggregated
)
SELECT
  with_metrics.*,
  CASE
    WHEN partition_name = 'excluded_product_overlap' THEN 'excluded_product_overlap_to_prevent_leakage'
    WHEN partition_name <> 'holdout' THEN 'training_only'
    WHEN scope = 'domain' AND (attempts < 20 OR distinct_domains < 1) THEN 'insufficient_reference_overlap'
    WHEN scope = 'platform' AND (attempts < 60 OR distinct_domains < 3) THEN 'insufficient_reference_overlap'
    WHEN scope = 'global' AND (attempts < 150 OR distinct_domains < 8) THEN 'insufficient_reference_overlap'
    WHEN scored_candidate_pages < 10 THEN 'insufficient_candidate_coverage'
    WHEN false_candidate_values > 0 THEN 'holdout_false_positive_risk'
    WHEN candidate_page_precision < 0.98 THEN 'holdout_false_positive_risk'
    WHEN candidate_page_precision_wilson_lower_95 < 0.90 THEN 'holdout_confidence_too_low'
    WHEN candidate_page_recall < baseline_exact_page_rate + 0.02 THEN 'no_material_improvement_over_baseline'
    ELSE 'advisory_candidate_for_manual_review'
  END AS evidence_status
FROM with_metrics;

COMMENT ON VIEW private.ean_shadow_ground_truth_method_stats IS
  'Label-based EAN strategy metrics from exact URL matches to the current reference corpus. Domain scope uses GTIN-disjoint product splits; platform/global scopes use unseen-domain holdout and exclude GTINs represented in training domains. Advisory only.';

REVOKE ALL ON FUNCTION private.is_valid_reference_gtin(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE private.ean_reference_corpus_sources, private.ean_reference_corpus FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE private.ean_shadow_ground_truth_pages, private.ean_shadow_ground_truth_method_stats FROM PUBLIC, anon, authenticated;
GRANT USAGE ON SCHEMA private TO service_role;
GRANT SELECT ON TABLE private.ean_reference_corpus_sources, private.ean_reference_corpus TO service_role;
GRANT SELECT ON TABLE private.ean_shadow_ground_truth_pages, private.ean_shadow_ground_truth_method_stats TO service_role;
