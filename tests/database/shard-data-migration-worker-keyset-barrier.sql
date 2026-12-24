BEGIN;

DO $physical_keyset_barrier$
DECLARE
  v_run_id uuid;
  v_lease uuid;
  v_shard text;
  v_target record;
  v_table_name text;
  v_receipts jsonb;
  v_current_rows jsonb;
  v_manifests jsonb;
  v_result jsonb;
  v_batch_id uuid := '66666666-6666-4666-8666-666666666666';
  v_payload_hash text := repeat('a',64);
  v_source_hash text;
  v_orphan_hash text;
  v_receipt_hash text;
  v_attempt integer;
BEGIN
  INSERT INTO public.shard_data_migration_targets(
    shard_id,project_ref,project_url,bucket_index,import_token_secret_name
  ) VALUES
    ('worker-8991','aaaaaaaaaaaaaaaaaaaa','https://aaaaaaaaaaaaaaaaaaaa.supabase.co',0,'test_import_8991'),
    ('worker-9991','bbbbbbbbbbbbbbbbbbbb','https://bbbbbbbbbbbbbbbbbbbb.supabase.co',1,'test_import_9991'),
    ('worker-7991','cccccccccccccccccccc','https://cccccccccccccccccccc.supabase.co',2,'test_import_7991'),
    ('worker-6991','dddddddddddddddddddd','https://dddddddddddddddddddd.supabase.co',3,'test_import_6991');

  INSERT INTO public.site_profiles(domain,platform,verified_urls,hints,ean_locations)
  VALUES ('source.example','fixture',1,'{}'::jsonb,'[]'::jsonb);

  SELECT prepared.run_id
  INTO v_run_id
  FROM jsonb_to_record(public.prepare_shard_data_migration(991)) AS prepared(run_id uuid);

  IF v_run_id IS NULL THEN
    RAISE EXCEPTION 'synthetic reconciliation run was not created';
  END IF;

  SELECT shard_id
  INTO v_shard
  FROM public.shard_data_migration_domain_assignments
  WHERE run_id=v_run_id AND canonical_domain='source.example'
  ORDER BY source_domain
  LIMIT 1;

  IF v_shard IS NULL THEN
    RAISE EXCEPTION 'source fixture did not receive a shard assignment';
  END IF;

  v_lease := public.claim_shard_data_migration_run(v_run_id,180);
  IF v_lease IS NULL THEN
    RAISE EXCEPTION 'synthetic reconciliation lease was not acquired';
  END IF;

  UPDATE public.shard_data_migration_progress
  SET is_complete=true,
      rows_exported=CASE WHEN shard_id=v_shard AND table_name='site_profiles' THEN 1 ELSE 0 END,
      batches_completed=CASE WHEN shard_id=v_shard AND table_name='site_profiles' THEN 1 ELSE 0 END,
      updated_at=now()
  WHERE run_id=v_run_id;

  INSERT INTO public.shard_data_migration_batches(
    run_id,shard_id,table_name,batch_id,payload_sha256,row_count
  ) VALUES (v_run_id,v_shard,'site_profiles',v_batch_id,v_payload_hash,1);

  v_source_hash := encode(
    extensions.digest(convert_to('source.example','UTF8'),'sha256'),
    'hex'
  );
  v_orphan_hash := encode(
    extensions.digest(convert_to('orphan.example','UTF8'),'sha256'),
    'hex'
  );
  v_receipt_hash := encode(
    extensions.digest(
      convert_to(v_batch_id::text || ':' || v_payload_hash || ':1','UTF8'),
      'sha256'
    ),
    'hex'
  );

  -- First pass intentionally simulates an orphan key replacing a valid key:
  -- physical row count is still one, so count-only reconciliation would pass.
  -- The second pass supplies the exact source key fingerprint and must pass.
  FOR v_attempt IN 1..2 LOOP
    v_manifests := '[]'::jsonb;

    FOR v_target IN
      SELECT shard_id,project_ref
      FROM public.shard_data_migration_targets
      WHERE enabled=true
      ORDER BY bucket_index
    LOOP
      v_receipts := '[]'::jsonb;
      v_current_rows := '[]'::jsonb;

      FOREACH v_table_name IN ARRAY ARRAY[
        'site_profiles','site_catalog_profiles','site_crawl_jobs',
        'site_categories','site_category_pages','site_crawl_candidates',
        'product_extractions','product_extraction_runs',
        'product_extraction_queue','product_enrichment_queue'
      ]
      LOOP
        IF v_target.shard_id=v_shard AND v_table_name='site_profiles' THEN
          v_receipts := v_receipts || jsonb_build_array(jsonb_build_object(
            'table_name',v_table_name,
            'batch_count',1,
            'rows_exported',1,
            'receipt_sha256',v_receipt_hash
          ));
          v_current_rows := v_current_rows || jsonb_build_array(jsonb_build_object(
            'table_name',v_table_name,
            'row_count',1,
            'primary_key_sha256',CASE WHEN v_attempt=1 THEN v_orphan_hash ELSE v_source_hash END
          ));
        ELSE
          v_receipts := v_receipts || jsonb_build_array(jsonb_build_object(
            'table_name',v_table_name,
            'batch_count',0,
            'rows_exported',0,
            'receipt_sha256',encode(extensions.digest(convert_to('','UTF8'),'sha256'),'hex')
          ));
          v_current_rows := v_current_rows || jsonb_build_array(jsonb_build_object(
            'table_name',v_table_name,
            'row_count',0,
            'primary_key_sha256',encode(extensions.digest(convert_to('','UTF8'),'sha256'),'hex')
          ));
        END IF;
      END LOOP;

      v_manifests := v_manifests || jsonb_build_array(jsonb_build_object(
        'run_id',v_run_id,
        'shard_id',v_target.shard_id,
        'project_ref',v_target.project_ref,
        'source_project_ref','dqbutacrhqqdlvcaheuh',
        'receipts',v_receipts,
        'current_rows',v_current_rows
      ));
    END LOOP;

    v_result := public.confirm_shard_data_migration_reconciliation(
      v_run_id,v_lease,v_manifests
    );

    IF v_attempt=1 THEN
      IF v_result->>'verified' IS DISTINCT FROM 'false'
         OR v_result->>'reason' IS DISTINCT FROM 'worker_physical_keyset_mismatch'
         OR v_result->>'table_name' IS DISTINCT FROM 'site_profiles' THEN
        RAISE EXCEPTION 'same-count orphan key was not rejected: %',v_result;
      END IF;
    ELSE
      IF v_result->>'verified' IS DISTINCT FROM 'true' THEN
        RAISE EXCEPTION 'matching worker/source primary-key sets should reconcile: %',v_result;
      END IF;
    END IF;
  END LOOP;

  IF has_function_privilege(
       'anon',
       'public.confirm_shard_data_migration_reconciliation(uuid,uuid,jsonb)',
       'EXECUTE'
     )
     OR has_function_privilege(
       'authenticated',
       'public.confirm_shard_data_migration_reconciliation(uuid,uuid,jsonb)',
       'EXECUTE'
     )
     OR NOT has_function_privilege(
       'service_role',
       'public.confirm_shard_data_migration_reconciliation(uuid,uuid,jsonb)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'coordinator reconciliation RPC privilege boundary is incorrect';
  END IF;
END;
$physical_keyset_barrier$;

ROLLBACK;
SELECT 'coordinator rejects same-count worker orphan keys and accepts exact primary-key parity' AS result;
