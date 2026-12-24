BEGIN;
DO $delta_capture$
DECLARE
  v_run uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  v_lease uuid;
  v_export jsonb;
  v_event_ids bigint[];
  v_shards text[] := ARRAY['worker-8991','worker-9991','worker-7991','worker-6991'];
  v_refs text[] := ARRAY[
    'aaaaaaaaaaaaaaaaaaaa','bbbbbbbbbbbbbbbbbbbb',
    'cccccccccccccccccccc','dddddddddddddddddddd'
  ];
  v_i integer;
  v_result jsonb;
  v_batch uuid;
  v_queue_id uuid;
BEGIN
  INSERT INTO public.shard_data_migration_targets(
    shard_id,project_ref,project_url,bucket_index,import_token_secret_name
  )
  SELECT v_shards[i],v_refs[i],'https://' || v_refs[i] || '.supabase.co',i-1,
         'delta_test_token_' || v_shards[i]
  FROM generate_subscripts(v_shards,1) i;

  INSERT INTO public.shard_data_migration_runs(
    run_id,status,source_project_ref,assignment_seed,copy_started_at,
    reconciliation_required,source_domain_count,unknown_queue_rows
  ) VALUES (
    v_run,'copying','dqbutacrhqqdlvcaheuh',131,now(),true,1,0
  );

  INSERT INTO public.shard_data_migration_domain_assignments(
    run_id,source_domain,canonical_domain,shard_id,bucket_index
  ) VALUES
    (v_run,'delta.example','delta.example','worker-8991',0);

  INSERT INTO public.shard_data_migration_progress(
    run_id,shard_id,bucket_index,table_name,table_order
  )
  SELECT v_run,s.shard_id,s.bucket_index,t.table_name,t.table_order
  FROM (VALUES
    ('worker-8991',0),('worker-9991',1),('worker-7991',2),('worker-6991',3)
  ) s(shard_id,bucket_index)
  CROSS JOIN (VALUES
    ('site_profiles',1),('site_catalog_profiles',2),('site_crawl_jobs',3),
    ('site_categories',4),('site_category_pages',5),('site_crawl_candidates',6),
    ('product_extractions',7),('product_extraction_runs',8),
    ('product_extraction_queue',9),('product_enrichment_queue',10)
  ) t(table_name,table_order);

  v_result := public.enable_shard_data_migration_delta_capture(v_run);
  IF v_result->>'enabled' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'delta capture was not enabled: %',v_result;
  END IF;

  INSERT INTO public.site_profiles(domain,platform,verified_urls,hints,ean_locations)
  VALUES ('delta.example','before',1,'{}'::jsonb,'[]'::jsonb);
  UPDATE public.site_profiles SET platform='after' WHERE domain='delta.example';

  IF (SELECT count(*) FROM public.shard_data_migration_deltas
      WHERE run_id=v_run AND shard_id='worker-8991'
        AND table_name='site_profiles' AND processed_at IS NULL) <> 2 THEN
    RAISE EXCEPTION 'insert/update must append two key-only delta events';
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='shard_data_migration_deltas'
      AND column_name IN ('row_data','payload','source_row')
  ) THEN
    RAISE EXCEPTION 'delta ledger must not store copies of source rows';
  END IF;

  v_lease := public.claim_shard_data_migration_run(v_run,180);
  IF v_lease IS NULL THEN
    RAISE EXCEPTION 'delta test lease was not acquired';
  END IF;

  v_export := public.export_shard_data_migration_delta_batch(
    v_run,v_lease,'worker-8991','site_profiles',25
  );
  IF (v_export->>'event_count')::integer <> 1
     OR jsonb_array_length(v_export->'event_ids') <> 2
     OR jsonb_array_length(v_export->'rows') <> 1
     OR v_export->'rows'->0->>'platform' <> 'after'
     OR jsonb_array_length(v_export->'delete_keys') <> 0 THEN
    RAISE EXCEPTION 'delta export must coalesce repeated keys to the latest row: %',v_export;
  END IF;

  SELECT array_agg(value::bigint)
  INTO v_event_ids
  FROM jsonb_array_elements_text(v_export->'event_ids') AS x(value);
  v_batch := 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
  PERFORM public.ack_shard_data_migration_delta_batch(
    v_run,v_lease,'worker-8991','site_profiles',v_event_ids,
    v_batch,repeat('a',64),1
  );

  DELETE FROM public.site_profiles WHERE domain='delta.example';
  v_export := public.export_shard_data_migration_delta_batch(
    v_run,v_lease,'worker-8991','site_profiles',25
  );
  IF (v_export->>'event_count')::integer <> 1
     OR jsonb_array_length(v_export->'rows') <> 0
     OR v_export->'delete_keys'->>0 <> 'delta.example' THEN
    RAISE EXCEPTION 'delete delta must export a tombstone key: %',v_export;
  END IF;
  SELECT array_agg(value::bigint)
  INTO v_event_ids
  FROM jsonb_array_elements_text(v_export->'event_ids') AS x(value);
  PERFORM public.ack_shard_data_migration_delta_batch(
    v_run,v_lease,'worker-8991','site_profiles',v_event_ids,
    'cccccccc-cccc-4ccc-8ccc-cccccccccccc',repeat('b',64),1
  );

  -- The queue has no domain column; its event owner must be inferred from URL.
  INSERT INTO public.product_extraction_queue(url,status)
  VALUES ('https://www.delta.example/product-two','pending')
  RETURNING id INTO v_queue_id;
  IF NOT EXISTS (
    SELECT 1 FROM public.shard_data_migration_deltas
    WHERE run_id=v_run AND shard_id='worker-8991'
      AND table_name='product_extraction_queue'
      AND primary_key=v_queue_id::text AND processed_at IS NULL
  ) THEN
    RAISE EXCEPTION 'extraction queue delta must infer its canonical domain from URL';
  END IF;

  -- An unassigned new domain is explicit and cannot disappear into another shard.
  INSERT INTO public.site_profiles(domain,platform,verified_urls,hints,ean_locations)
  VALUES ('brand-new-unassigned.example','fixture',1,'{}'::jsonb,'[]'::jsonb);
  IF NOT EXISTS (
    SELECT 1 FROM public.shard_data_migration_deltas
    WHERE run_id=v_run AND shard_id IS NULL
      AND canonical_domain='brand-new-unassigned.example'
      AND processed_at IS NULL
  ) THEN
    RAISE EXCEPTION 'new unassigned domain must become a reconciliation blocker';
  END IF;

  IF (SELECT delta_capture_enabled FROM public.shard_data_migration_runs WHERE run_id=v_run) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'delta capture must remain active during copying';
  END IF;

  -- The supported prepare helper creates assignments and enables capture
  -- before returning, without requiring a second operator/API call.
  UPDATE public.shard_data_migration_runs
  SET status='cancelled',delta_capture_enabled=false,lease_token=NULL,lease_until=NULL
  WHERE run_id=v_run;

  v_result := public.prepare_shard_data_migration_with_delta_capture(131);
  IF v_result->'delta_capture'->>'enabled' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'atomic prepare helper did not enable delta capture: %',v_result;
  END IF;
  IF (SELECT count(*) FROM public.shard_data_migration_progress
      WHERE run_id=(v_result->>'run_id')::uuid) <> 40 THEN
    RAISE EXCEPTION 'atomic prepare helper must create 40 progress tasks';
  END IF;
  IF (SELECT delta_capture_enabled FROM public.shard_data_migration_runs
      WHERE run_id=(v_result->>'run_id')::uuid) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'atomic prepare helper returned before delta capture was active';
  END IF;
END;
$delta_capture$;
ROLLBACK;

SELECT 'coordinator delta capture, coalescing, tombstones, URL-domain inference and unassigned-domain blocking passed' AS result;
