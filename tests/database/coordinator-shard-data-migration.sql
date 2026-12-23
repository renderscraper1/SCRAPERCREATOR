CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE IF NOT EXISTS vault.decrypted_secrets(name text PRIMARY KEY,decrypted_secret text NOT NULL);

BEGIN;
DO $test$
DECLARE
  v_run uuid;
  v_lease uuid;
  v_shard text;
  v_export jsonb;
  v_rows jsonb;
  v_digest text;
  v_next text;
  v_admin text := 'coordinator-import-test-token';
  v_token text;
BEGIN
  INSERT INTO public.shard_data_migration_targets(shard_id,project_ref,project_url,bucket_index,import_token_secret_name)
  VALUES
   ('worker-8991','aaaaaaaaaaaaaaaaaaaa','https://aaaaaaaaaaaaaaaaaaaa.supabase.co',0,'test_import_8991'),
   ('worker-9991','bbbbbbbbbbbbbbbbbbbb','https://bbbbbbbbbbbbbbbbbbbb.supabase.co',1,'test_import_9991'),
   ('worker-7991','cccccccccccccccccccc','https://cccccccccccccccccccc.supabase.co',2,'test_import_7991'),
   ('worker-6991','dddddddddddddddddddd','https://dddddddddddddddddddd.supabase.co',3,'test_import_6991');

  INSERT INTO vault.decrypted_secrets(name,decrypted_secret) VALUES
   ('test_import_8991','worker-import-token-8991'),
   ('test_import_9991','worker-import-token-9991'),
   ('test_import_7991','worker-import-token-7991'),
   ('test_import_6991','worker-import-token-6991'),
   ('test_migration_admin','coordinator-import-test-token');

  INSERT INTO private.shard_data_migration_admin_tokens(token_hash,token_name)
  VALUES (encode(extensions.digest(convert_to(v_admin,'UTF8'),'sha256'),'hex'),'test-admin');
  IF NOT public.verify_shard_data_migration_admin_token(v_admin) THEN
    RAISE EXCEPTION 'migration admin token verification failed';
  END IF;
  IF public.verify_shard_data_migration_admin_token('not-the-admin-token') THEN
    RAISE EXCEPTION 'invalid migration admin token accepted';
  END IF;

  INSERT INTO public.site_profiles(domain,platform,verified_urls,hints,ean_locations)
  VALUES
    ('test.example','fixture',2,'{"seed":true}'::jsonb,'[]'::jsonb),
    ('www.test.example','fixture-alias',1,'{}'::jsonb,'[]'::jsonb);

  INSERT INTO public.product_extractions(url,domain,name,brand,ean,ean_verified,status,confidence,evidence,price,currency)
  VALUES (
    'https://test.example/product-one','test.example','Fixture Product','Fixture Brand',
    '4006381333931',true,'complete',0.99,'{"source":"coordinator-migration-test"}'::jsonb,
    9999999999.9999,'ARS'
  );

  INSERT INTO public.product_extraction_queue(url,status)
  VALUES ('https://www.test.example/product-two','pending');

  SELECT run_id INTO v_run
  FROM jsonb_to_record(public.prepare_shard_data_migration(131)) AS x(run_id uuid);

  IF v_run IS NULL THEN
    RAISE EXCEPTION 'migration run did not return an id';
  END IF;
  IF (SELECT count(*) FROM public.shard_data_migration_progress WHERE run_id=v_run) <> 40 THEN
    RAISE EXCEPTION 'expected 40 table/shard progress records';
  END IF;
  IF (SELECT count(DISTINCT shard_id) FROM public.shard_data_migration_domain_assignments
      WHERE run_id=v_run AND canonical_domain='test.example') <> 1 THEN
    RAISE EXCEPTION 'www alias and canonical domain were assigned to multiple shards';
  END IF;

  SELECT shard_id INTO v_shard
  FROM public.shard_data_migration_domain_assignments
  WHERE run_id=v_run AND canonical_domain='test.example'
  ORDER BY source_domain LIMIT 1;

  v_lease := public.claim_shard_data_migration_run(v_run,180);
  IF v_lease IS NULL THEN
    RAISE EXCEPTION 'migration run lease was not acquired';
  END IF;

  v_export := public.export_shard_data_migration_batch(
    v_run,v_lease,v_shard,'site_profiles',NULL,500
  );
  v_rows := v_export->'rows';
  IF jsonb_array_length(v_rows) <> 2 THEN
    RAISE EXCEPTION 'site profile alias export should contain 2 rows: %',v_export;
  END IF;
  v_digest := encode(extensions.digest(convert_to(v_rows::text,'UTF8'),'sha256'),'hex');
  IF v_digest <> v_export->>'payload_sha256' THEN
    RAISE EXCEPTION 'source export digest does not match its JSON payload';
  END IF;
  v_next := v_export->>'next_cursor';
  PERFORM public.advance_shard_data_migration_progress(
    v_run,v_lease,v_shard,'site_profiles',NULL,v_next,
    '66666666-6666-4666-8666-666666666666',
    v_digest,2,true
  );

  v_export := public.export_shard_data_migration_batch(
    v_run,v_lease,v_shard,'product_extractions',NULL,500
  );
  IF jsonb_array_length(v_export->'rows') <> 1 THEN
    RAISE EXCEPTION 'product extraction row was not exported';
  END IF;
  IF (v_export->'rows'->0->>'global_product_id') IS NOT NULL
     OR (v_export->'rows'->0->>'identity_candidate_id') IS NOT NULL
     OR (v_export->'rows'->0->>'identity_status') <> 'unmatched' THEN
    RAISE EXCEPTION 'worker export must strip coordinator-owned global identity links';
  END IF;
  IF jsonb_typeof(v_export->'rows'->0->'price') <> 'string'
     OR v_export->'rows'->0->>'price' <> '9999999999.9999' THEN
    RAISE EXCEPTION 'product price must be exported as exact decimal text for Edge transport';
  END IF;

  v_token := public.get_shard_data_import_token(v_shard);
  IF v_token IS NULL OR length(v_token) < 20 THEN
    RAISE EXCEPTION 'Vault-backed import token retrieval failed';
  END IF;

  IF has_table_privilege('anon','public.shard_data_migration_progress','SELECT')
     OR has_table_privilege('authenticated','public.shard_data_migration_progress','SELECT')
     OR NOT has_table_privilege('service_role','public.shard_data_migration_progress','SELECT') THEN
    RAISE EXCEPTION 'migration progress must be service_role-only';
  END IF;
  IF (SELECT count(*) FROM public.product_extractions) <> 1
     OR (SELECT count(*) FROM public.product_extraction_queue) <> 1 THEN
    RAISE EXCEPTION 'source rows must remain untouched during copy';
  END IF;

  PERFORM public.release_shard_data_migration_run(v_run,v_lease,NULL);
END;
$test$;
ROLLBACK;
SELECT 'coordinator domain assignments, batch export, digest, identity isolation and source preservation passed' AS result;
