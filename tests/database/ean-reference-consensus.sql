-- Cross-family EAN consensus benchmark regression.
-- Candidate values stay inside private benchmark calculations and never enter output.

DO $consensus_integrity$
DECLARE
  v_correct_pages bigint;
  v_false_pages bigint;
  v_supported_pages bigint;
  v_incomplete_pages bigint;
  v_scored_pages bigint;
BEGIN
  SELECT
    coalesce(sum(unambiguous_correct_candidate_pages),0),
    coalesce(sum(false_candidate_pages),0),
    coalesce(sum(pages_with_supported_candidate),0)
  INTO v_correct_pages,v_false_pages,v_supported_pages
  FROM private.ean_shadow_ground_truth_consensus_stats
  WHERE scope='domain'
    AND scope_key='centraloeste.com.ar'
    AND required_method_count=2
    AND required_family_count=2
    AND partition_name IN ('train','holdout');

  IF v_correct_pages <> 1 OR v_false_pages <> 0 OR v_supported_pages <> 1 THEN
    RAISE EXCEPTION 'Correct 2x2 consensus mismatch: correct=% false=% supported=%',
      v_correct_pages,v_false_pages,v_supported_pages;
  END IF;

  SELECT
    coalesce(sum(false_candidate_pages),0),
    coalesce(sum(pages_with_supported_candidate),0)
  INTO v_false_pages,v_supported_pages
  FROM private.ean_shadow_ground_truth_consensus_stats
  WHERE scope='domain'
    AND scope_key='elahorroonline.com.ar'
    AND required_method_count=2
    AND required_family_count=2
    AND partition_name IN ('train','holdout');

  IF v_false_pages <> 1 OR v_supported_pages <> 1 THEN
    RAISE EXCEPTION 'False cross-family consensus not detected: false=% supported=%',
      v_false_pages,v_supported_pages;
  END IF;

  SELECT
    coalesce(sum(incomplete_preview_pages),0),
    coalesce(sum(scored_pages),0)
  INTO v_incomplete_pages,v_scored_pages
  FROM private.ean_shadow_ground_truth_consensus_stats
  WHERE scope='domain'
    AND scope_key='farmanor.com.ar'
    AND required_method_count=2
    AND required_family_count=2
    AND partition_name IN ('train','holdout');

  IF v_incomplete_pages <> 1 OR v_scored_pages <> 0 THEN
    RAISE EXCEPTION 'Incomplete candidate preview was not excluded: incomplete=% scored=%',
      v_incomplete_pages,v_scored_pages;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM private.ean_shadow_ground_truth_consensus_stats
    WHERE partition_name='holdout'
      AND scope='global'
      AND required_method_count=2
      AND required_family_count=2
      AND evidence_status <> 'insufficient_reference_overlap'
  ) THEN
    RAISE EXCEPTION 'Small global holdout must remain below sample-size gate';
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='private'
      AND table_name='ean_shadow_ground_truth_consensus_stats'
      AND column_name IN (
        'candidate_gtin_key','reference_ean','normalized_url','candidate_value','extracted_ean'
      )
  ) THEN
    RAISE EXCEPTION 'Consensus benchmark view must not expose raw GTIN values or URLs';
  END IF;

  IF has_table_privilege('anon','private.ean_shadow_ground_truth_consensus_stats','SELECT')
     OR has_table_privilege('authenticated','private.ean_shadow_ground_truth_consensus_stats','SELECT') THEN
    RAISE EXCEPTION 'Client roles must not read the private consensus benchmark';
  END IF;

  IF NOT has_table_privilege('service_role','private.ean_shadow_ground_truth_consensus_stats','SELECT') THEN
    RAISE EXCEPTION 'service_role must read the private consensus benchmark';
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.ean_shadow_ground_truth_consensus_stats
    WHERE selection_changed OR precedence_changed OR promotion_allowed
  ) THEN
    RAISE EXCEPTION 'Consensus diagnostics must remain read-only and non-promotable';
  END IF;
END;
$consensus_integrity$;

SELECT 'leakage-safe EAN consensus benchmark regression passed' AS result;
