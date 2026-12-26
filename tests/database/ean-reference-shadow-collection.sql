-- Bounded reference-page shadow capture regression.
-- This fixture uses a disposable database only; it never touches live product rows.

DO $collector_empty$
BEGIN
  IF to_regclass('private.ean_reference_corpus_normalized_url_source_idx') IS NULL THEN
    RAISE EXCEPTION 'The reference corpus must have a leading normalized_url index for shadow joins';
  END IF;

  IF (SELECT indexdef FROM pg_indexes
      WHERE schemaname='private'
        AND indexname='ean_reference_corpus_normalized_url_source_idx')
     NOT LIKE '%(normalized_url, source_blob_sha)%' THEN
    RAISE EXCEPTION 'The normalized reference URL index has the wrong key order';
  END IF;

  IF EXISTS (SELECT 1 FROM private.ean_shadow_reference_captures) THEN
    RAISE EXCEPTION 'The campaign must remain dormant until the explicit prepare action is called';
  END IF;

  IF has_table_privilege('anon','private.ean_shadow_reference_captures','SELECT')
     OR has_table_privilege('authenticated','private.ean_shadow_reference_captures','SELECT')
     OR NOT has_table_privilege('service_role','private.ean_shadow_reference_captures','SELECT') THEN
    RAISE EXCEPTION 'Shadow capture table permissions are not service-role-only';
  END IF;

  IF has_function_privilege('anon','public.prepare_ean_reference_shadow_collection(integer)','EXECUTE')
     OR has_function_privilege('authenticated','public.claim_ean_reference_shadow_jobs(integer,integer)','EXECUTE')
     OR has_function_privilege('anon','public.record_ean_reference_shadow_result(uuid,uuid,text,integer,text,text,boolean,text,jsonb,text,integer)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.prepare_ean_reference_shadow_collection(integer)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.claim_ean_reference_shadow_jobs(integer,integer)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.record_ean_reference_shadow_result(uuid,uuid,text,integer,text,text,boolean,text,jsonb,text,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'Shadow collector RPC permissions are not service-role-only';
  END IF;
END;
$collector_empty$;

DO $collector_campaign$
DECLARE
  v_prepared jsonb;
  v_total integer;
  v_domains integer;
  v_claim_count integer;
  v_claim_domains integer;
  v_claim_platforms integer;
  v_eligible_platforms integer;
  v_claimed_domains text[];
  v_claimed_platforms text[];
  v_repeat_domain text;
  v_repeat_platform text;
  v_repeat_capture_id uuid;
  v_last_attempt_at timestamptz;
  v_job record;
  v_wrong_lease_rejected boolean := false;
  v_invalid_payload_rejected boolean := false;
  v_non_ean_rejected boolean := false;
  v_recorded jsonb;
  v_benchmark_pages integer;
  v_selected_variant_gtin text;
  v_variant_exclusions integer;
  v_variant_metric_rows integer;
BEGIN
  v_prepared := public.prepare_ean_reference_shadow_collection(300);
  v_total := (v_prepared->>'total')::integer;

  IF v_total < 150 OR v_total > 300 THEN
    RAISE EXCEPTION 'Expected a bounded unseen-domain campaign of 150-300 URLs; got %',v_total;
  END IF;

  SELECT count(DISTINCT capture.reference_domain)
  INTO v_domains
  FROM private.ean_shadow_reference_captures capture
  WHERE capture.status='pending';

  IF v_domains < 8 THEN
    RAISE EXCEPTION 'Campaign must span at least eight unseen domains; got %',v_domains;
  END IF;

  IF EXISTS (
    WITH pages AS (
      SELECT
        reference_domain,
        lpad(reference_ean,14,'0') AS gtin_key,
        mod(abs(hashtext('ean-ground-truth-domain-v1|'||reference_domain)::bigint),10000)<2000 AS is_holdout
      FROM private.ean_reference_corpus
      WHERE source_blob_sha='44d430eccac54ee11b61931f24de1aca5647ca00'
    )
    SELECT 1
    FROM private.ean_shadow_reference_captures holdout
    JOIN pages training
      ON training.gtin_key=lpad(holdout.reference_ean,14,'0')
     AND training.is_holdout=false
    WHERE holdout.status='pending'
  ) THEN
    RAISE EXCEPTION 'Campaign leaked a shared GTIN from a training domain into holdout';
  END IF;

  SELECT count(DISTINCT capture.reference_platform)
  INTO v_eligible_platforms
  FROM private.ean_shadow_reference_captures capture
  WHERE capture.status='pending'
    AND capture.next_attempt_at <= clock_timestamp()
    AND capture.attempts < 2
    AND NOT EXISTS (
      SELECT 1
      FROM private.ean_shadow_reference_captures active
      WHERE active.reference_domain = capture.reference_domain
        AND active.status = 'processing'
        AND active.lease_until > clock_timestamp()
    )
    AND NOT EXISTS (
      SELECT 1
      FROM private.ean_shadow_reference_captures recent
      WHERE recent.reference_domain = capture.reference_domain
        AND recent.last_attempt_at > clock_timestamp() - interval '60 seconds'
    )
    AND NOT EXISTS (
      SELECT 1
      FROM private.ean_shadow_reference_captures recent_success
      WHERE recent_success.reference_domain = capture.reference_domain
        AND recent_success.status = 'succeeded'
        AND recent_success.captured_at > clock_timestamp() - interval '5 minutes'
    );

  -- Simulate an older attempt in a domain while leaving another domain on
  -- the same platform untouched. The claim must prefer the untouched domain.
  SELECT repeat_capture.reference_domain,repeat_capture.reference_platform,repeat_capture.id
  INTO v_repeat_domain,v_repeat_platform,v_repeat_capture_id
  FROM private.ean_shadow_reference_captures repeat_capture
  WHERE repeat_capture.status='pending'
    AND repeat_capture.next_attempt_at <= clock_timestamp()
    AND repeat_capture.attempts=0
    AND NOT EXISTS (
      SELECT 1 FROM private.ean_shadow_reference_captures prior
      WHERE prior.reference_domain=repeat_capture.reference_domain
        AND prior.last_attempt_at IS NOT NULL
    )
    AND EXISTS (
      SELECT 1 FROM private.ean_shadow_reference_captures fresh
      WHERE fresh.reference_platform=repeat_capture.reference_platform
        AND fresh.reference_domain<>repeat_capture.reference_domain
        AND fresh.status='pending'
        AND fresh.next_attempt_at <= clock_timestamp()
        AND fresh.attempts=0
        AND NOT EXISTS (
          SELECT 1 FROM private.ean_shadow_reference_captures fresh_prior
          WHERE fresh_prior.reference_domain=fresh.reference_domain
            AND fresh_prior.last_attempt_at IS NOT NULL
        )
    )
  ORDER BY
    md5('ean-shadow-platform-round-robin-v1|' || repeat_capture.reference_platform),
    repeat_capture.reference_platform,
    repeat_capture.reference_domain,
    repeat_capture.id
  LIMIT 1;

  IF v_repeat_capture_id IS NULL THEN
    RAISE EXCEPTION 'Expected two never-attempted domains on at least one eligible platform';
  END IF;

  UPDATE private.ean_shadow_reference_captures
  SET attempts=1,
      last_attempt_at=clock_timestamp()-interval '10 minutes',
      updated_at=clock_timestamp()
  WHERE id=v_repeat_capture_id;

  SELECT count(*),count(DISTINCT reference_domain),count(DISTINCT reference_platform),
         array_agg(reference_domain),array_agg(reference_platform)
  INTO v_claim_count,v_claim_domains,v_claim_platforms,v_claimed_domains,v_claimed_platforms
  FROM public.claim_ean_reference_shadow_jobs(5,120);

  IF v_claim_count <> 5 OR v_claim_domains <> 5 THEN
    RAISE EXCEPTION 'Claim must return five jobs from five distinct domains; rows=% domains=%',
      v_claim_count,v_claim_domains;
  END IF;

  IF v_claim_platforms <> least(5,v_eligible_platforms) THEN
    RAISE EXCEPTION 'A batch must take one job from each eligible platform before a second round; claimed=% eligible=%',
      v_claim_platforms,v_eligible_platforms;
  END IF;

  IF v_repeat_domain = ANY(v_claimed_domains) THEN
    RAISE EXCEPTION 'Claim repeated domain % while an unseen domain on platform % was available',
      v_repeat_domain,v_repeat_platform;
  END IF;

  IF NOT (v_repeat_platform = ANY(v_claimed_platforms)) THEN
    RAISE EXCEPTION 'Expected the platform with an unseen-domain choice to be included in the round-robin batch';
  END IF;

  SELECT *
  INTO v_job
  FROM public.claim_ean_reference_shadow_jobs(1,120)
  LIMIT 1;

  IF v_job.id IS NULL OR v_job.lease_token IS NULL THEN
    RAISE EXCEPTION 'Expected an additional claimed job with a lease token';
  END IF;
  IF v_job.reference_domain = ANY(v_claimed_domains) THEN
    RAISE EXCEPTION 'A second claim reused a root domain within the active cooldown';
  END IF;
  SELECT last_attempt_at INTO v_last_attempt_at
  FROM private.ean_shadow_reference_captures WHERE id=v_job.id;
  IF v_last_attempt_at IS NULL THEN
    RAISE EXCEPTION 'Claim did not persist the domain cooldown timestamp';
  END IF;

  BEGIN
    PERFORM public.record_ean_reference_shadow_result(
      v_job.id,v_job.lease_token,'failed',200,NULL,NULL,false,NULL,
      '{}'::jsonb,NULL,125
    );
  EXCEPTION WHEN raise_exception THEN
    v_invalid_payload_rejected := SQLERRM = 'ean_shadow_trials_payload_invalid';
  END;

  IF NOT v_invalid_payload_rejected THEN
    RAISE EXCEPTION 'Collector did not reject a non-array strategy-trials payload';
  END IF;

  BEGIN
    PERFORM public.record_ean_reference_shadow_result(
      v_job.id,gen_random_uuid(),'succeeded',200,NULL,v_job.reference_ean,true,
      'visible_labelled_barcode',
      jsonb_build_array(jsonb_build_object(
        'field','ean','strategy_id','ean:visible_labelled_barcode','strategy_kind','visible_dom',
        'attempted',true,'candidate_found',true,'candidate_count',1,'valid_candidate_count',1,
        'selected',false,'candidate_values',jsonb_build_array(jsonb_build_object(
          'value',v_job.reference_ean,'valid',true,'selected',false,'corroborated',true,'reason',null
        ))
      )),
      repeat('a',64),125
    );
  EXCEPTION WHEN raise_exception THEN
    v_wrong_lease_rejected := SQLERRM = 'ean_shadow_lease_mismatch';
  END;

  IF NOT v_wrong_lease_rejected THEN
    RAISE EXCEPTION 'A stale or forged lease token was not rejected';
  END IF;

  BEGIN
    PERFORM public.record_ean_reference_shadow_result(
      v_job.id,v_job.lease_token,'succeeded',200,NULL,v_job.reference_ean,true,
      'visible_labelled_barcode',
      jsonb_build_array(jsonb_build_object(
        'field','brand','strategy_id','brand:visible_labelled_brand','strategy_kind','visible_dom',
        'attempted',true,'candidate_found',true,'candidate_count',1,'valid_candidate_count',1,
        'selected',false,'candidate_values','[]'::jsonb
      )),
      repeat('b',64),125
    );
  EXCEPTION WHEN raise_exception THEN
    v_non_ean_rejected := SQLERRM = 'ean_shadow_trials_must_be_ean_only';
  END;

  IF NOT v_non_ean_rejected THEN
    RAISE EXCEPTION 'Collector accepted a non-EAN strategy payload';
  END IF;

  -- Simulate a Shopify-like product page: the selected option is Black,
  -- but the independent reference label belongs to the Red variant.
  v_selected_variant_gtin := CASE
    WHEN lpad(v_job.reference_ean,14,'0') = lpad('7798135512385',14,'0')
      THEN '7798135512408'
    ELSE '7798135512385'
  END;

  v_recorded := public.record_ean_reference_shadow_result(
    v_job.id,v_job.lease_token,'succeeded',200,NULL,v_selected_variant_gtin,true,
    'visible_variant_labelled_gtin',
    jsonb_build_array(
      jsonb_build_object(
        'field','ean',
        'strategy_id','ean:visible_variant_labelled_gtin',
        'strategy_kind','visible_dom',
        'attempted',true,
        'candidate_found',true,
        'candidate_count',2,
        'valid_candidate_count',2,
        'selected',true,
        'selected_variant_label','Black',
        'candidate_values',jsonb_build_array(
          jsonb_build_object(
            'value',v_selected_variant_gtin,'valid',true,'selected',true,
            'corroborated',false,'reason',null,'variant_label','Black'
          ),
          jsonb_build_object(
            'value',v_job.reference_ean,'valid',true,'selected',false,
            'corroborated',false,'reason',null,'variant_label','Red'
          )
        )
      ),
      jsonb_build_object(
        'field','ean',
        'strategy_id','ean:script_variable',
        'strategy_kind','embedded_script',
        'attempted',true,
        'candidate_found',true,
        'candidate_count',1,
        'valid_candidate_count',1,
        'selected',false,
        'candidate_values',jsonb_build_array(jsonb_build_object(
          'value',v_job.reference_ean,'valid',true,'selected',false,
          'corroborated',false,'reason',null
        ))
      )
    ),
    repeat('a',64),125
  );

  IF v_recorded->>'status' <> 'succeeded' THEN
    RAISE EXCEPTION 'Shadow result was not persisted as succeeded: %',v_recorded;
  END IF;

  SELECT count(*)
  INTO v_benchmark_pages
  FROM private.ean_shadow_ground_truth_pages
  WHERE normalized_url = (
    SELECT normalized_url FROM private.ean_shadow_reference_captures WHERE id = v_job.id
  )
    AND jsonb_array_length(ean_strategy_trials) = 2
    AND selected_ean_method = 'visible_variant_labelled_gtin';

  IF v_benchmark_pages <> 1 THEN
    RAISE EXCEPTION 'Successful EAN capture did not join the benchmark with both variant-labelled trials';
  END IF;

  SELECT count(*)
  INTO v_variant_exclusions
  FROM private.ean_shadow_ground_truth_variant_scope_exclusions
  WHERE normalized_url = (
    SELECT normalized_url FROM private.ean_shadow_reference_captures WHERE id = v_job.id
  )
    AND scope = 'global'
    AND partition_name = 'holdout'
    AND exclusion_reason = 'reference_gtin_maps_to_nonselected_variant';

  IF v_variant_exclusions <> 1 THEN
    RAISE EXCEPTION 'Variant-mismatched reference was not reported in the diagnostic view; got %',
      v_variant_exclusions;
  END IF;

  SELECT count(*)
  INTO v_variant_metric_rows
  FROM private.ean_shadow_ground_truth_method_stats
  WHERE scope = 'domain'
    AND scope_key = v_job.reference_domain
    AND partition_name = 'holdout'
    AND strategy_id IN ('ean:visible_variant_labelled_gtin','ean:script_variable');

  IF v_variant_metric_rows <> 0 THEN
    RAISE EXCEPTION 'Variant-mismatched page leaked into method accuracy metrics; rows=%',
      v_variant_metric_rows;
  END IF;

  IF has_table_privilege('anon','private.ean_shadow_reference_captures','INSERT')
     OR has_table_privilege('authenticated','private.ean_shadow_reference_captures','UPDATE')
     OR NOT has_table_privilege('service_role','private.ean_shadow_ground_truth_pages','SELECT')
     OR NOT has_table_privilege('service_role','private.ean_shadow_ground_truth_variant_scope_exclusions','SELECT') THEN
    RAISE EXCEPTION 'Shadow capture access boundary changed';
  END IF;
END;
$collector_campaign$;

SELECT 'bounded EAN shadow collection regression passed' AS result;
