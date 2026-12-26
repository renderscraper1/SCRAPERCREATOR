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
  v_claimed_domains text[];
  v_last_attempt_at timestamptz;
  v_job record;
  v_wrong_lease_rejected boolean := false;
  v_invalid_payload_rejected boolean := false;
  v_non_ean_rejected boolean := false;
  v_recorded jsonb;
  v_benchmark_pages integer;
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

  SELECT count(*),count(DISTINCT reference_domain),count(DISTINCT reference_platform),array_agg(reference_domain)
  INTO v_claim_count,v_claim_domains,v_claim_platforms,v_claimed_domains
  FROM public.claim_ean_reference_shadow_jobs(5,120);

  IF v_claim_count <> 5 OR v_claim_domains <> 5 THEN
    RAISE EXCEPTION 'Claim must return five jobs from five distinct domains; rows=% domains=%',
      v_claim_count,v_claim_domains;
  END IF;

  IF v_claim_platforms < 3 THEN
    RAISE EXCEPTION 'A five-job batch must interleave at least three platforms; got %',v_claim_platforms;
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

  v_recorded := public.record_ean_reference_shadow_result(
    v_job.id,v_job.lease_token,'succeeded',200,NULL,v_job.reference_ean,true,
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

  IF v_recorded->>'status' <> 'succeeded' THEN
    RAISE EXCEPTION 'Shadow result was not persisted as succeeded: %',v_recorded;
  END IF;

  SELECT count(*)
  INTO v_benchmark_pages
  FROM private.ean_shadow_ground_truth_pages
  WHERE normalized_url = (
    SELECT normalized_url FROM private.ean_shadow_reference_captures WHERE id = v_job.id
  )
    AND jsonb_array_length(ean_strategy_trials) = 1;

  IF v_benchmark_pages <> 1 THEN
    RAISE EXCEPTION 'Successful EAN capture did not join the independent benchmark view';
  END IF;

  IF has_table_privilege('anon','private.ean_shadow_reference_captures','INSERT')
     OR has_table_privilege('authenticated','private.ean_shadow_reference_captures','UPDATE')
     OR NOT has_table_privilege('service_role','private.ean_shadow_ground_truth_pages','SELECT') THEN
    RAISE EXCEPTION 'Shadow capture access boundary changed';
  END IF;
END;
$collector_campaign$;

SELECT 'bounded EAN shadow collection regression passed' AS result;
