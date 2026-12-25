-- Explicit leakage-safe splits and independent label metrics.
-- This refines the initial EAN reference views without changing extraction precedence.

CREATE OR REPLACE VIEW private.ean_shadow_ground_truth_splits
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
)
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
FROM domain_partitioned;

COMMENT ON TABLE private.ean_shadow_ground_truth_splits IS
  'Deterministic GTIN-disjoint product splits within each domain and unseen-domain plus GTIN-disjoint splits for platform/global comparisons.';

CREATE OR REPLACE VIEW private.ean_shadow_ground_truth_method_stats
WITH (security_invoker = true)
AS
WITH trial_rows AS (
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
  FROM private.ean_shadow_ground_truth_splits scoped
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
    WHEN scope = 'domain' AND attempts < 20 THEN 'insufficient_reference_overlap'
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

COMMENT ON TABLE private.ean_shadow_ground_truth_method_stats IS
  'Label-based EAN strategy metrics from exact URL matches to the current reference corpus. Domain scope uses GTIN-disjoint product splits; platform/global scopes use unseen-domain holdout and exclude GTINs represented in training domains. Advisory only.';

REVOKE ALL ON TABLE private.ean_shadow_ground_truth_splits FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE private.ean_shadow_ground_truth_method_stats FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.ean_shadow_ground_truth_splits, private.ean_shadow_ground_truth_method_stats TO service_role;
