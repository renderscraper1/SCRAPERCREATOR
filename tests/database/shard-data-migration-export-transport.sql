BEGIN;

DO $test$
DECLARE
  v_run uuid;
  v_lease uuid;
  v_shard text;
  v_export jsonb;
  v_rows jsonb;
  v_rows_text text;
  v_digest text;
BEGIN
  INSERT INTO public.shard_data_migration_targets(
    shard_id,project_ref,project_url,bucket_index,import_token_secret_name
  ) VALUES
    ('worker-8991','aaaaaaaaaaaaaaaaaaaa','https://aaaaaaaaaaaaaaaaaaaa.supabase.co',0,'test_import_8991'),
    ('worker-9991','bbbbbbbbbbbbbbbbbbbb','https://bbbbbbbbbbbbbbbbbbbb.supabase.co',1,'test_import_9991'),
    ('worker-7991','cccccccccccccccccccc','https://cccccccccccccccccccc.supabase.co',2,'test_import_7991'),
    ('worker-6991','dddddddddddddddddddd','https://dddddddddddddddddddd.supabase.co',3,'test_import_6991');

  INSERT INTO public.site_profiles(domain,platform,verified_urls,hints,ean_locations)
  VALUES (
    'digest.example','fixture',2,
    '{"quoted":"comma, colon: slash /","nested":{"safe":12}}'::jsonb,
    '[]'::jsonb
  );
  INSERT INTO public.site_catalog_profiles(domain,confidence,evidence)
  VALUES ('digest.example',0.1234,'{"source":"transport-test"}'::jsonb);
  INSERT INTO public.product_extractions(
    url,domain,name,brand,ean,ean_verified,status,confidence,evidence,price,currency
  ) VALUES (
    'https://digest.example/product','digest.example','Digest Fixture','Fixture Brand',
    '4006381333931',true,'complete',0.9876,'{"source":"transport-test"}'::jsonb,
    9999999999.9999,'ARS'
  );
  INSERT INTO public.product_extraction_runs(id,url,domain,status)
  OVERRIDING SYSTEM VALUE
  VALUES (
    9223372036854775806,
    'https://digest.example/product',
    'digest.example',
    'completed'
  );

  SELECT run_id INTO v_run
  FROM jsonb_to_record(public.prepare_shard_data_migration(991)) AS x(run_id uuid);
  SELECT shard_id INTO v_shard
  FROM public.shard_data_migration_domain_assignments
  WHERE run_id=v_run AND canonical_domain='digest.example'
  ORDER BY source_domain LIMIT 1;
  v_lease := public.claim_shard_data_migration_run(v_run,180);
  IF v_lease IS NULL THEN
    RAISE EXCEPTION 'migration run lease was not acquired';
  END IF;

  v_export := public.export_shard_data_migration_batch_transport(
    v_run,v_lease,v_shard,'site_profiles',NULL,100
  );
  v_rows_text := v_export->>'rows_json_text';
  v_digest := encode(extensions.digest(convert_to(v_rows_text,'UTF8'),'sha256'),'hex');
  IF v_digest IS DISTINCT FROM v_export->>'payload_sha256' THEN
    RAISE EXCEPTION 'site profile raw JSONB text digest mismatch';
  END IF;
  v_rows := v_rows_text::jsonb;
  IF jsonb_array_length(v_rows) <> 1 OR v_rows->0->>'domain' <> 'digest.example' THEN
    RAISE EXCEPTION 'site profile transport JSON did not round-trip';
  END IF;

  v_export := public.export_shard_data_migration_batch_transport(
    v_run,v_lease,v_shard,'site_catalog_profiles',NULL,100
  );
  v_rows := (v_export->>'rows_json_text')::jsonb;
  IF jsonb_typeof(v_rows->0->'confidence') <> 'number'
     OR (v_rows->0->>'confidence')::numeric <> 0.1234 THEN
    RAISE EXCEPTION 'numeric confidence source value was not preserved';
  END IF;

  v_export := public.export_shard_data_migration_batch_transport(
    v_run,v_lease,v_shard,'product_extractions',NULL,100
  );
  v_rows := (v_export->>'rows_json_text')::jsonb;
  IF jsonb_typeof(v_rows->0->'price') <> 'string'
     OR v_rows->0->>'price' <> '9999999999.9999'
     OR jsonb_typeof(v_rows->0->'confidence') <> 'string'
     OR v_rows->0->>'confidence' <> '0.9876' THEN
    RAISE EXCEPTION 'product extraction exact decimal text was not preserved';
  END IF;

  v_export := public.export_shard_data_migration_batch_transport(
    v_run,v_lease,v_shard,'product_extraction_runs',NULL,100
  );
  v_rows_text := v_export->>'rows_json_text';
  v_rows := v_rows_text::jsonb;
  IF v_rows->0->>'id' <> '9223372036854775806' THEN
    RAISE EXCEPTION 'bigint source ID was not exported exactly';
  END IF;
  v_digest := encode(extensions.digest(convert_to(v_rows_text,'UTF8'),'sha256'),'hex');
  IF v_digest IS DISTINCT FROM v_export->>'payload_sha256' THEN
    RAISE EXCEPTION 'product run source digest mismatch';
  END IF;

  IF has_function_privilege('anon',
       'public.export_shard_data_migration_batch_transport(uuid,uuid,text,text,text,integer)','EXECUTE')
     OR has_function_privilege('authenticated',
       'public.export_shard_data_migration_batch_transport(uuid,uuid,text,text,text,integer)','EXECUTE')
     OR NOT has_function_privilege('service_role',
       'public.export_shard_data_migration_batch_transport(uuid,uuid,text,text,text,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'transport export RPC privilege boundary is incorrect';
  END IF;

  PERFORM public.release_shard_data_migration_run(v_run,v_lease,NULL);
END;
$test$;

ROLLBACK;
SELECT 'source JSONB digest, numeric precision, bigint and privilege checks passed' AS result;
