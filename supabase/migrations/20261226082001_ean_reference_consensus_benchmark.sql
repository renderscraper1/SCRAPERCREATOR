-- Leakage-safe, label-based evaluation of cross-method EAN consensus.
-- Only aggregate counts are exposed; candidate GTIN values never leave the view definition.
-- This view is advisory telemetry and cannot select or promote an EAN.

CREATE OR REPLACE VIEW private.ean_shadow_ground_truth_consensus_stats
WITH (security_invoker = true)
AS
WITH thresholds(required_method_count, required_family_count) AS (
  VALUES (2,2),(3,2),(2,3),(3,3),(4,3)
),
eligible_pages AS (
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
    scoped.ean_strategy_trials,
    (
      private.is_valid_reference_gtin(regexp_replace(coalesce(scoped.extracted_ean,''),'[^0-9]','','g'))
      AND lpad(regexp_replace(coalesce(scoped.extracted_ean,''),'[^0-9]','','g'),14,'0')
          = lpad(scoped.reference_ean,14,'0')
    ) AS baseline_exact_match
  FROM private.ean_shadow_ground_truth_splits scoped
  WHERE NOT EXISTS (
    SELECT 1
    FROM private.ean_shadow_ground_truth_variant_scope_exclusions excluded
    WHERE excluded.scope = scoped.scope
      AND excluded.scope_key = scoped.scope_key
      AND excluded.split_policy = scoped.split_policy
      AND excluded.partition_name = scoped.partition_name
      AND excluded.source_blob_sha = scoped.source_blob_sha
      AND excluded.normalized_url = scoped.normalized_url
  )
),
trial_rows AS (
  SELECT
    page.scope,
    page.scope_key,
    page.split_policy,
    page.partition_name,
    page.source_blob_sha,
    page.normalized_url,
    page.reference_domain,
    page.reference_ean,
    page.extracted_ean,
    page.baseline_exact_match,
    trial.value AS trial,
    CASE
      WHEN coalesce(trial.value->>'candidate_count','') ~ '^[0-9]+$'
        THEN (trial.value->>'candidate_count')::integer
      ELSE jsonb_array_length(
        CASE
          WHEN jsonb_typeof(trial.value->'candidate_values') = 'array'
            THEN trial.value->'candidate_values'
          ELSE '[]'::jsonb
        END
      )
    END AS declared_candidate_count,
    CASE
      WHEN jsonb_typeof(trial.value->'candidate_values') = 'array'
        THEN jsonb_array_length(trial.value->'candidate_values')
      ELSE 0
    END AS preview_candidate_count,
    trial.value->>'strategy_id' AS strategy_id,
    coalesce(nullif(trial.value->>'strategy_kind',''),'unknown') AS strategy_kind
  FROM eligible_pages page
  CROSS JOIN LATERAL jsonb_array_elements(
    CASE
      WHEN jsonb_typeof(page.ean_strategy_trials) = 'array'
        THEN page.ean_strategy_trials
      ELSE '[]'::jsonb
    END
  ) AS trial(value)
  WHERE trial.value->>'attempted' = 'true'
    AND nullif(trial.value->>'strategy_id','') IS NOT NULL
),
page_previews AS (
  SELECT
    scope,scope_key,split_policy,partition_name,source_blob_sha,normalized_url,
    count(*)::integer AS attempted_strategy_count,
    bool_and(declared_candidate_count <= preview_candidate_count) AS all_candidate_previews_complete,
    count(*) FILTER (WHERE declared_candidate_count > preview_candidate_count)::integer
      AS incomplete_strategy_previews
  FROM trial_rows
  GROUP BY scope,scope_key,split_policy,partition_name,source_blob_sha,normalized_url
),
candidate_rows AS (
  SELECT
    trial.scope,trial.scope_key,trial.split_policy,trial.partition_name,
    trial.source_blob_sha,trial.normalized_url,trial.reference_domain,trial.reference_ean,
    lpad(regexp_replace(coalesce(candidate.value->>'value',''),'[^0-9]','','g'),14,'0')
      AS candidate_gtin_key,
    trial.strategy_id,
    trial.strategy_kind,
    (
      coalesce((candidate.value->>'selected')::boolean,false)
      OR coalesce((trial.trial->>'selected')::boolean,false)
    ) AS selected_by_legacy
  FROM trial_rows trial
  CROSS JOIN LATERAL jsonb_array_elements(
    CASE
      WHEN jsonb_typeof(trial.trial->'candidate_values') = 'array'
        THEN trial.trial->'candidate_values'
      ELSE '[]'::jsonb
    END
  ) AS candidate(value)
  WHERE candidate.value->>'valid' = 'true'
    AND private.is_valid_reference_gtin(
      regexp_replace(coalesce(candidate.value->>'value',''),'[^0-9]','','g')
    )
),
candidate_support AS (
  SELECT
    scope,scope_key,split_policy,partition_name,source_blob_sha,normalized_url,
    reference_domain,reference_ean,candidate_gtin_key,
    count(DISTINCT strategy_id)::integer AS method_count,
    count(DISTINCT strategy_kind) FILTER (
      WHERE strategy_kind NOT IN ('','unknown')
    )::integer AS family_count,
    bool_or(selected_by_legacy) AS selected_by_legacy
  FROM candidate_rows
  GROUP BY
    scope,scope_key,split_policy,partition_name,source_blob_sha,normalized_url,
    reference_domain,reference_ean,candidate_gtin_key
),
page_thresholds AS (
  SELECT
    page.scope,page.scope_key,page.split_policy,page.partition_name,page.source_blob_sha,
    page.normalized_url,page.reference_domain,page.reference_ean,page.extracted_ean,
    page.baseline_exact_match,
    threshold.required_method_count,
    threshold.required_family_count,
    coalesce(preview.attempted_strategy_count,0) AS attempted_strategy_count,
    coalesce(preview.all_candidate_previews_complete,false) AS all_candidate_previews_complete,
    coalesce(preview.incomplete_strategy_previews,0) AS incomplete_strategy_previews,
    count(candidate.candidate_gtin_key) FILTER (
      WHERE candidate.method_count >= threshold.required_method_count
        AND candidate.family_count >= threshold.required_family_count
    )::integer AS supported_candidate_count,
    count(candidate.candidate_gtin_key) FILTER (
      WHERE candidate.method_count >= threshold.required_method_count
        AND candidate.family_count >= threshold.required_family_count
        AND candidate.candidate_gtin_key = lpad(page.reference_ean,14,'0')
    )::integer AS correct_candidate_count,
    count(candidate.candidate_gtin_key) FILTER (
      WHERE candidate.method_count >= threshold.required_method_count
        AND candidate.family_count >= threshold.required_family_count
        AND candidate.candidate_gtin_key <> lpad(page.reference_ean,14,'0')
    )::integer AS false_candidate_count,
    count(candidate.candidate_gtin_key) FILTER (
      WHERE candidate.method_count >= threshold.required_method_count
        AND candidate.family_count >= threshold.required_family_count
        AND candidate.selected_by_legacy
    )::integer AS legacy_selected_supported_candidate_count
  FROM eligible_pages page
  CROSS JOIN thresholds threshold
  LEFT JOIN page_previews preview
    ON preview.scope=page.scope
   AND preview.scope_key=page.scope_key
   AND preview.split_policy=page.split_policy
   AND preview.partition_name=page.partition_name
   AND preview.source_blob_sha=page.source_blob_sha
   AND preview.normalized_url=page.normalized_url
  LEFT JOIN candidate_support candidate
    ON candidate.scope=page.scope
   AND candidate.scope_key=page.scope_key
   AND candidate.split_policy=page.split_policy
   AND candidate.partition_name=page.partition_name
   AND candidate.source_blob_sha=page.source_blob_sha
   AND candidate.normalized_url=page.normalized_url
   AND candidate.reference_domain=page.reference_domain
   AND candidate.reference_ean=page.reference_ean
  GROUP BY
    page.scope,page.scope_key,page.split_policy,page.partition_name,page.source_blob_sha,
    page.normalized_url,page.reference_domain,page.reference_ean,page.extracted_ean,
    page.baseline_exact_match,threshold.required_method_count,threshold.required_family_count,
    preview.attempted_strategy_count,preview.all_candidate_previews_complete,
    preview.incomplete_strategy_previews
),
aggregated AS (
  SELECT
    source_blob_sha,scope,scope_key,split_policy,partition_name,
    required_method_count,required_family_count,
    count(*)::bigint AS attempts,
    count(DISTINCT reference_domain)::bigint AS distinct_domains,
    count(*) FILTER (WHERE all_candidate_previews_complete)::bigint AS scored_pages,
    count(*) FILTER (WHERE NOT all_candidate_previews_complete)::bigint AS incomplete_preview_pages,
    count(*) FILTER (
      WHERE all_candidate_previews_complete AND supported_candidate_count > 0
    )::bigint AS pages_with_supported_candidate,
    count(*) FILTER (
      WHERE all_candidate_previews_complete
        AND supported_candidate_count = 1
        AND correct_candidate_count = 1
        AND false_candidate_count = 0
    )::bigint AS unambiguous_correct_candidate_pages,
    count(*) FILTER (
      WHERE all_candidate_previews_complete AND false_candidate_count > 0
    )::bigint AS false_candidate_pages,
    count(*) FILTER (
      WHERE all_candidate_previews_complete
        AND (
          supported_candidate_count > 1
          OR (correct_candidate_count > 0 AND false_candidate_count > 0)
        )
    )::bigint AS conflicting_candidate_pages,
    coalesce(sum(supported_candidate_count) FILTER (
      WHERE all_candidate_previews_complete
    ),0)::bigint AS supported_candidate_values,
    coalesce(sum(correct_candidate_count) FILTER (
      WHERE all_candidate_previews_complete
    ),0)::bigint AS correct_candidate_values,
    coalesce(sum(false_candidate_count) FILTER (
      WHERE all_candidate_previews_complete
    ),0)::bigint AS false_candidate_values,
    count(*) FILTER (WHERE baseline_exact_match)::bigint AS baseline_exact_pages,
    count(*) FILTER (WHERE coalesce(extracted_ean,'') = '')::bigint AS baseline_missing_ean_pages,
    count(*) FILTER (
      WHERE all_candidate_previews_complete
        AND supported_candidate_count = 1
        AND correct_candidate_count = 1
        AND false_candidate_count = 0
        AND NOT baseline_exact_match
    )::bigint AS potential_ean_recovery_pages,
    count(*) FILTER (
      WHERE all_candidate_previews_complete
        AND supported_candidate_count = 1
        AND correct_candidate_count = 1
        AND false_candidate_count = 0
        AND coalesce(extracted_ean,'') = ''
    )::bigint AS potential_missing_ean_recovery_pages,
    count(*) FILTER (
      WHERE all_candidate_previews_complete
        AND legacy_selected_supported_candidate_count > 0
    )::bigint AS pages_where_legacy_selected_supported_candidate
  FROM page_thresholds
  GROUP BY source_blob_sha,scope,scope_key,split_policy,partition_name,
    required_method_count,required_family_count
),
metrics AS (
  SELECT
    aggregated.*,
    round(
      unambiguous_correct_candidate_pages::numeric
        / nullif(pages_with_supported_candidate,0),4
    ) AS candidate_page_precision,
    round(
      unambiguous_correct_candidate_pages::numeric / nullif(attempts,0),4
    ) AS candidate_page_recall,
    round(
      pages_with_supported_candidate::numeric / nullif(scored_pages,0),4
    ) AS candidate_page_coverage,
    round(
      correct_candidate_values::numeric
        / nullif(supported_candidate_values,0),4
    ) AS candidate_value_precision,
    round(
      baseline_exact_pages::numeric / nullif(attempts,0),4
    ) AS baseline_exact_page_rate,
    round(
      potential_ean_recovery_pages::numeric / nullif(attempts,0),4
    ) AS potential_ean_recovery_rate,
    CASE
      WHEN pages_with_supported_candidate = 0 THEN NULL::numeric
      ELSE round((
        (unambiguous_correct_candidate_pages::numeric / pages_with_supported_candidate)
        + (3.8416::numeric / (2 * pages_with_supported_candidate))
        - 1.96 * sqrt(
            (
              (unambiguous_correct_candidate_pages::numeric / pages_with_supported_candidate)
              * (1 - unambiguous_correct_candidate_pages::numeric / pages_with_supported_candidate)
              / pages_with_supported_candidate
            )
            + (3.8416::numeric / (4 * pages_with_supported_candidate * pages_with_supported_candidate))
          )
      ) / (1 + 3.8416::numeric / pages_with_supported_candidate),4)
    END AS candidate_page_precision_wilson_lower_95
  FROM aggregated
)
SELECT
  metrics.*,
  false AS selection_changed,
  false AS precedence_changed,
  false AS promotion_allowed,
  CASE
    WHEN partition_name = 'excluded_product_overlap'
      THEN 'excluded_product_overlap_to_prevent_leakage'
    WHEN partition_name <> 'holdout'
      THEN 'training_only'
    WHEN scope = 'domain' AND attempts < 20
      THEN 'insufficient_reference_overlap'
    WHEN scope = 'platform' AND (attempts < 60 OR distinct_domains < 3)
      THEN 'insufficient_reference_overlap'
    WHEN scope = 'global' AND (attempts < 150 OR distinct_domains < 8)
      THEN 'insufficient_reference_overlap'
    WHEN incomplete_preview_pages > 0
      THEN 'incomplete_candidate_preview'
    WHEN pages_with_supported_candidate < 10
      THEN 'insufficient_candidate_coverage'
    WHEN false_candidate_values > 0 OR coalesce(candidate_page_precision,0) < 0.98
      THEN 'holdout_false_positive_risk'
    WHEN candidate_page_precision_wilson_lower_95 < 0.90
      THEN 'holdout_confidence_too_low'
    WHEN potential_ean_recovery_pages = 0
      THEN 'holdout_no_observed_recovery_opportunity'
    ELSE 'advisory_candidate_for_manual_review'
  END AS evidence_status
FROM metrics;

COMMENT ON VIEW private.ean_shadow_ground_truth_consensus_stats IS
  'Leakage-safe label-based diagnostics for cross-method/cross-family EAN candidate consensus. Reports aggregates only, excludes unresolved variant scope and incomplete candidate previews, and never selects/promotes EAN values.';

REVOKE ALL ON TABLE private.ean_shadow_ground_truth_consensus_stats
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.ean_shadow_ground_truth_consensus_stats TO service_role;
