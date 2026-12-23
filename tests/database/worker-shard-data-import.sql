BEGIN;
DO $test$
DECLARE
  v_run uuid := '22222222-2222-4222-8222-222222222222';
  v_batch uuid;
  v_rows jsonb;
  v_row jsonb;
  v_digest text;
  v_result jsonb;
  v_global_before bigint;
  v_sequence_id bigint;
  v_backlog bigint;
BEGIN
  IF public.verify_shard_data_import_token('worker-test','not-a-valid-token') THEN
    RAISE EXCEPTION 'unknown migration token must be rejected';
  END IF;

  INSERT INTO private.shard_data_import_tokens(shard_id,token_hash)
  VALUES ('worker-test',encode(extensions.digest(convert_to('worker-import-test-token','UTF8'),'sha256'),'hex'));

  IF NOT public.verify_shard_data_import_token('worker-test','worker-import-test-token') THEN
    RAISE EXCEPTION 'valid migration token was rejected';
  END IF;

  v_rows := jsonb_build_array(jsonb_build_object(
    'domain','test.example',
    'platform','fixture',
    'verified_urls',3,
    'ean_locations','[]'::jsonb,
    'hints','{}'::jsonb,
    'updated_at',now()
  ));
  v_digest := encode(extensions.digest(convert_to(v_rows::text,'UTF8'),'sha256'),'hex');
  v_batch := '11111111-1111-4111-8111-111111111111';

  v_result := public.apply_shard_data_import_batch(
    v_run,'worker-test','dqbutacrhqqdlvcaheuh','site_profiles',
    v_batch,v_rows,v_digest,jsonb_array_length(v_rows)
  );
  IF v_result->>'already_applied' <> 'false' THEN
    RAISE EXCEPTION 'first import must not report replay: %',v_result;
  END IF;

  v_result := public.apply_shard_data_import_batch(
    v_run,'worker-test','dqbutacrhqqdlvcaheuh','site_profiles',
    v_batch,v_rows,v_digest,jsonb_array_length(v_rows)
  );
  IF v_result->>'already_applied' <> 'true' THEN
    RAISE EXCEPTION 'repeated import must return idempotent receipt: %',v_result;
  END IF;
  IF (SELECT count(*) FROM public.site_profiles WHERE domain='test.example') <> 1 THEN
    RAISE EXCEPTION 'site profile duplicate detected after replay';
  END IF;

  INSERT INTO public.product_extractions(
    url,domain,name,brand,ean,ean_verified,status,confidence,evidence,
    price, currency, price_observation_status
  ) VALUES (
    'https://test.example/product-one','test.example','Fixture Product','Fixture Brand',
    '4006381333931',true,'complete',0.99,'{"source":"worker-import-test"}'::jsonb,
    9999999999.9999,'ARS','observed'
  )
  RETURNING to_jsonb(product_extractions.*) INTO v_row;
  DELETE FROM public.product_extractions WHERE url='https://test.example/product-one';
  v_global_before := (SELECT count(*) FROM public.global_products);

  v_row := v_row || jsonb_build_object(
    'price','9999999999.9999',
    'global_product_id',NULL,
    'identity_candidate_id',NULL,
    'identity_status','unmatched',
    'identity_confidence',0
  );
  v_rows := jsonb_build_array(v_row);
  v_digest := encode(extensions.digest(convert_to(v_rows::text,'UTF8'),'sha256'),'hex');
  v_batch := '33333333-3333-4333-8333-333333333333';
  PERFORM public.apply_shard_data_import_batch(
    v_run,'worker-test','dqbutacrhqqdlvcaheuh','product_extractions',
    v_batch,v_rows,v_digest,1
  );

  IF (SELECT global_product_id FROM public.product_extractions
      WHERE url='https://test.example/product-one') IS NOT NULL THEN
    RAISE EXCEPTION 'worker must not create a local global identity link';
  END IF;
  IF (SELECT count(*) FROM public.global_products) <> v_global_before THEN
    RAISE EXCEPTION 'worker must not create local global_products records';
  END IF;
  IF (SELECT price_observation_status FROM public.product_extractions
      WHERE url='https://test.example/product-one') <> 'observed' THEN
    RAISE EXCEPTION 'price-observation trigger changed source snapshot';
  END IF;
  IF (SELECT price FROM public.product_extractions
      WHERE url='https://test.example/product-one') <> 9999999999.9999::numeric THEN
    RAISE EXCEPTION 'exact decimal price was not restored after string transport';
  END IF;

  INSERT INTO public.product_extraction_queue(url,status,attempts,max_attempts)
  VALUES ('https://test.example/product-two','pending',1,5)
  RETURNING to_jsonb(product_extraction_queue.*) INTO v_row;
  DELETE FROM public.product_extraction_queue WHERE url='https://test.example/product-two';
  v_rows := jsonb_build_array(v_row);
  v_digest := encode(extensions.digest(convert_to(v_rows::text,'UTF8'),'sha256'),'hex');
  v_batch := '44444444-4444-4444-8444-444444444444';
  PERFORM public.apply_shard_data_import_batch(
    v_run,'worker-test','dqbutacrhqqdlvcaheuh','product_extraction_queue',
    v_batch,v_rows,v_digest,1
  );

  SELECT active_count INTO v_backlog
  FROM private.product_extraction_queue_backlog_state WHERE singleton;
  IF v_backlog <> 1 THEN
    RAISE EXCEPTION 'active queue counter must match imported pending row, got %',v_backlog;
  END IF;

  INSERT INTO public.product_extraction_runs(url,domain,status,platform,created_at)
  VALUES ('https://test.example/product-one','test.example','complete','fixture',now())
  RETURNING id INTO v_sequence_id;
  DELETE FROM public.product_extraction_runs WHERE id=v_sequence_id;
  SELECT to_jsonb(r.*) INTO v_row
  FROM public.product_extraction_runs r WHERE false;
  v_rows := jsonb_build_array(jsonb_build_object(
    'id',v_sequence_id,'url','https://test.example/product-one','domain','test.example',
    'status','complete','platform','fixture','ai_used',false,'ai_model',null,
    'ai_input_tokens',0,'ai_output_tokens',0,'duration_ms',20,'error_code',null,'created_at',now()
  ));
  v_digest := encode(extensions.digest(convert_to(v_rows::text,'UTF8'),'sha256'),'hex');
  v_batch := '55555555-5555-4555-8555-555555555555';
  PERFORM public.apply_shard_data_import_batch(
    v_run,'worker-test','dqbutacrhqqdlvcaheuh','product_extraction_runs',
    v_batch,v_rows,v_digest,1
  );
  IF (SELECT count(*) FROM public.product_extraction_runs WHERE id=v_sequence_id) <> 1 THEN
    RAISE EXCEPTION 'identity sequence key was not preserved';
  END IF;

  -- A later batch may refresh the same row. The conflict update must preserve
  -- the original GENERATED ALWAYS identity value and update only non-key data.
  v_rows := jsonb_build_array(jsonb_build_object(
    'id',v_sequence_id,'url','https://test.example/product-one-refreshed','domain','test.example',
    'status','complete','platform','fixture','ai_used',false,'ai_model',null,
    'ai_input_tokens',0,'ai_output_tokens',0,'duration_ms',25,'error_code',null,'created_at',now()
  ));
  v_digest := encode(extensions.digest(convert_to(v_rows::text,'UTF8'),'sha256'),'hex');
  v_batch := '66666666-6666-4666-8666-666666666666';
  PERFORM public.apply_shard_data_import_batch(
    v_run,'worker-test','dqbutacrhqqdlvcaheuh','product_extraction_runs',
    v_batch,v_rows,v_digest,1
  );
  IF (SELECT count(*) FROM public.product_extraction_runs WHERE id=v_sequence_id) <> 1
     OR (SELECT url FROM public.product_extraction_runs WHERE id=v_sequence_id)
       <> 'https://test.example/product-one-refreshed' THEN
    RAISE EXCEPTION 'identity conflict update must preserve the id and update only mutable columns';
  END IF;

  -- Replaying the same receipt must be harmless and keep the refreshed row.
  PERFORM public.apply_shard_data_import_batch(
    v_run,'worker-test','dqbutacrhqqdlvcaheuh','product_extraction_runs',
    v_batch,v_rows,v_digest,1
  );
  IF (SELECT count(*) FROM public.product_extraction_runs WHERE id=v_sequence_id) <> 1 THEN
    RAISE EXCEPTION 'replayed identity batch duplicated the imported row';
  END IF;

  -- Simulate drift during a bulk copy: finalization must recompute the exact
  -- queue count instead of trusting the incremental trigger counter.
  UPDATE private.product_extraction_queue_backlog_state
  SET active_count = 999
  WHERE singleton;

  v_result := public.finish_shard_data_import('worker-test');
  IF v_result->>'runtime_status' <> 'standby' THEN
    RAISE EXCEPTION 'worker must remain in standby after import';
  END IF;
  IF (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 1
     OR (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton)
       <> (SELECT count(*) FROM public.product_extraction_queue WHERE status IN ('pending','processing')) THEN
    RAISE EXCEPTION 'finish must reconcile the exact active backlog counter';
  END IF;
  IF has_function_privilege('anon','public.apply_shard_data_import_batch(uuid,text,text,text,uuid,jsonb,text,integer)','EXECUTE')
     OR has_function_privilege('authenticated','public.apply_shard_data_import_batch(uuid,text,text,text,uuid,jsonb,text,integer)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.apply_shard_data_import_batch(uuid,text,text,text,uuid,jsonb,text,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'import RPC must be service_role-only';
  END IF;
END;
$test$;
ROLLBACK;
SELECT 'worker shard data import authentication, idempotency, identity isolation and queue accounting passed' AS result;
