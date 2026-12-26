-- Keep EAN strategy metrics variant-aligned when product pages publish
-- different GTINs for colour/size variants. These rows remain visible in a
-- diagnostic view but do not count as strategy false positives or baseline misses.

CREATE OR REPLACE VIEW private.ean_shadow_ground_truth_variant_scope_exclusions
WITH (security_invoker = true)
AS
WITH variant_rows AS (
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
    variant_trial.value AS variant_trial
  FROM private.ean_shadow_ground_truth_splits scoped
  CROSS JOIN LATERAL jsonb_array_elements(
    CASE
      WHEN jsonb_typeof(scoped.ean_strategy_trials) = 'array'
        THEN scoped.ean_strategy_trials
      ELSE '[]'::jsonb
    END
  ) AS variant_trial(value)
  WHERE variant_trial.value->>'attempted' = 'true'
    AND variant_trial.value->>'strategy_id' = 'ean:visible_variant_labelled_gtin'
),
classified AS (
  SELECT
    variant_rows.*,
    CASE
      WHEN (
        CASE
          WHEN coalesce(variant_trial->>'candidate_count','') ~ '^[0-9]{1,3}$'
            THEN (variant_trial->>'candidate_count')::integer
          ELSE jsonb_array_length(
            CASE
              WHEN jsonb_typeof(variant_trial->'candidate_values') = 'array'
                THEN variant_trial->'candidate_values'
              ELSE '[]'::jsonb
            END
          )
        END > 1
        AND NOT EXISTS (
          SELECT 1
          FROM jsonb_array_elements(
            CASE
              WHEN jsonb_typeof(variant_trial->'candidate_values') = 'array'
                THEN variant_trial->'candidate_values'
              ELSE '[]'::jsonb
            END
          ) selected_candidate(value)
          WHERE selected_candidate.value->>'selected' = 'true'
        )
      ) THEN 'active_variant_not_resolved'
      ELSE 'reference_gtin_maps_to_nonselected_variant'
    END AS exclusion_reason,
    coalesce(variant_trial->>'selected_variant_label','') AS selected_variant_label,
    CASE
      WHEN jsonb_typeof(variant_trial->'candidate_values') = 'array'
        THEN variant_trial->'candidate_values'
      ELSE '[]'::jsonb
    END AS variant_candidates
  FROM variant_rows
)
SELECT
  scope,
  scope_key,
  split_policy,
  partition_name,
  source_blob_sha,
  normalized_url,
  reference_domain,
  reference_platform,
  reference_ean,
  selected_variant_label,
  variant_candidates,
  exclusion_reason
FROM classified
WHERE exclusion_reason = 'active_variant_not_resolved'
   OR (
     selected_variant_label <> ''
     AND EXISTS (
       SELECT 1
       FROM jsonb_array_elements(variant_candidates) reference_candidate(value)
       WHERE reference_candidate.value->>'selected' IS DISTINCT FROM 'true'
         AND reference_candidate.value->>'valid' = 'true'
         AND private.is_valid_reference_gtin(regexp_replace(
           coalesce(reference_candidate.value->>'value',''), '[^0-9]', '', 'g'
         ))
         AND lpad(regexp_replace(
           coalesce(reference_candidate.value->>'value',''), '[^0-9]', '', 'g'
         ), 14, '0') = lpad(reference_ean, 14, '0')
     )
     AND NOT EXISTS (
       SELECT 1
       FROM jsonb_array_elements(variant_candidates) selected_reference_candidate(value)
       WHERE selected_reference_candidate.value->>'selected' = 'true'
         AND selected_reference_candidate.value->>'valid' = 'true'
         AND private.is_valid_reference_gtin(regexp_replace(
           coalesce(selected_reference_candidate.value->>'value',''), '[^0-9]', '', 'g'
         ))
         AND lpad(regexp_replace(
           coalesce(selected_reference_candidate.value->>'value',''), '[^0-9]', '', 'g'
         ), 14, '0') = lpad(reference_ean, 14, '0')
     )
   );

COMMENT ON VIEW private.ean_shadow_ground_truth_variant_scope_exclusions IS
  'Holdout pages excluded from strategy accuracy scoring because their independent GTIN label belongs to a non-selected product variant or the active variant was not resolved. Review separately; do not count these as extractor false positives.';

REVOKE ALL ON TABLE private.ean_shadow_ground_truth_variant_scope_exclusions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.ean_shadow_ground_truth_variant_scope_exclusions TO service_role;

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
    -- Do not score page-level candidates against a GTIN label belonging to
    -- another product variant. A variant GTIN trial is the explicit source
    -- of comparability evidence: either the active variant was not resolved
    -- across multiple candidates, or the reference GTIN belongs only to an
    -- unselected variant on the page.
    AND NOT EXISTS (
      SELECT 1
      FROM jsonb_array_elements(
        CASE
          WHEN jsonb_typeof(scoped.ean_strategy_trials) = 'array'
            THEN scoped.ean_strategy_trials
          ELSE '[]'::jsonb
        END
      ) variant_trial(value)
      WHERE variant_trial.value->>'strategy_id' = 'ean:visible_variant_labelled_gtin'
        AND (
          (
            CASE
              WHEN coalesce(variant_trial.value->>'candidate_count','') ~ '^[0-9]{1,3}),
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


                THEN (variant_trial.value->>'candidate_count')::integer
              ELSE jsonb_array_length(
                CASE
                  WHEN jsonb_typeof(variant_trial.value->'candidate_values') = 'array'
                    THEN variant_trial.value->'candidate_values'
                  ELSE '[]'::jsonb
                END
              )
            END > 1
            AND NOT EXISTS (
              SELECT 1
              FROM jsonb_array_elements(
                CASE
                  WHEN jsonb_typeof(variant_trial.value->'candidate_values') = 'array'
                    THEN variant_trial.value->'candidate_values'
                  ELSE '[]'::jsonb
                END
              ) selected_candidate(value)
              WHERE selected_candidate.value->>'selected' = 'true'
            )
          )
          OR
          (
            nullif(variant_trial.value->>'selected_variant_label','') IS NOT NULL
            AND EXISTS (
              SELECT 1
              FROM jsonb_array_elements(
                CASE
                  WHEN jsonb_typeof(variant_trial.value->'candidate_values') = 'array'
                    THEN variant_trial.value->'candidate_values'
                  ELSE '[]'::jsonb
                END
              ) reference_candidate(value)
              WHERE reference_candidate.value->>'selected' IS DISTINCT FROM 'true'
                AND reference_candidate.value->>'valid' = 'true'
                AND private.is_valid_reference_gtin(regexp_replace(
                  coalesce(reference_candidate.value->>'value',''), '[^0-9]', '', 'g'
                ))
                AND lpad(regexp_replace(
                  coalesce(reference_candidate.value->>'value',''), '[^0-9]', '', 'g'
                ), 14, '0') = lpad(scoped.reference_ean, 14, '0')
            )
            AND NOT EXISTS (
              SELECT 1
              FROM jsonb_array_elements(
                CASE
                  WHEN jsonb_typeof(variant_trial.value->'candidate_values') = 'array'
                    THEN variant_trial.value->'candidate_values'
                  ELSE '[]'::jsonb
                END
              ) selected_reference_candidate(value)
              WHERE selected_reference_candidate.value->>'selected' = 'true'
                AND selected_reference_candidate.value->>'valid' = 'true'
                AND private.is_valid_reference_gtin(regexp_replace(
                  coalesce(selected_reference_candidate.value->>'value',''), '[^0-9]', '', 'g'
                ))
                AND lpad(regexp_replace(
                  coalesce(selected_reference_candidate.value->>'value',''), '[^0-9]', '', 'g'
                ), 14, '0') = lpad(scoped.reference_ean, 14, '0')
            )
          )
        )
    )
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

COMMENT ON VIEW private.ean_shadow_ground_truth_method_stats IS
  'Label-based EAN strategy metrics from exact URL matches to current independent GTIN references. Variant-scope-incomparable pages are separated into ean_shadow_ground_truth_variant_scope_exclusions. Domain/platform/global split and holdout promotion guards remain advisory-only.';

REVOKE ALL ON TABLE private.ean_shadow_ground_truth_method_stats FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.ean_shadow_ground_truth_method_stats TO service_role;
