BEGIN;

DO $keyset_manifest$
DECLARE
  v_manifest jsonb;
  v_test_run_id uuid := gen_random_uuid();
  v_site_profiles jsonb;
  v_expected_hash text;
BEGIN
  INSERT INTO public.site_profiles(domain,platform,verified_urls,hints,ean_locations)
  VALUES
    ('physical-a.example','fixture',1,'{}'::jsonb,'[]'::jsonb),
    ('physical-b.example','fixture',1,'{}'::jsonb,'[]'::jsonb);

  v_manifest := public.get_shard_data_import_reconciliation(
    v_test_run_id,
    'worker-keyset-test',
    'dqbutacrhqqdlvcaheuh'
  );

  IF v_manifest->>'run_id' IS DISTINCT FROM v_test_run_id::text THEN
    RAISE EXCEPTION 'worker reconciliation manifest must retain the requested run identity';
  END IF;

  IF jsonb_typeof(v_manifest->'current_rows') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_manifest->'current_rows') <> 10 THEN
    RAISE EXCEPTION 'worker keyset manifest must return ten physical table summaries: %',v_manifest;
  END IF;

  SELECT value INTO v_site_profiles
  FROM jsonb_array_elements(v_manifest->'current_rows')
  WHERE value->>'table_name'='site_profiles';

  v_expected_hash := encode(
    extensions.digest(
      convert_to('physical-a.example' || chr(10) || 'physical-b.example','UTF8'),
      'sha256'
    ),
    'hex'
  );

  IF (v_site_profiles->>'row_count')::bigint <> 2
     OR v_site_profiles->>'primary_key_sha256' IS DISTINCT FROM v_expected_hash THEN
    RAISE EXCEPTION 'worker primary-key fingerprint mismatch: expected %, received %',
      v_expected_hash,v_site_profiles;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(v_manifest->'current_rows') AS item(value)
    WHERE coalesce(item.value->>'primary_key_sha256','') !~ '^[0-9a-f]{64}
  ) THEN
    RAISE EXCEPTION 'every physical table must include a valid count and SHA-256 fingerprint';
  END IF;

  IF has_function_privilege(
       'anon',
       'public.get_shard_data_import_reconciliation(uuid,text,text)',
       'EXECUTE'
     )
     OR has_function_privilege(
       'authenticated',
       'public.get_shard_data_import_reconciliation(uuid,text,text)',
       'EXECUTE'
     )
     OR NOT has_function_privilege(
       'service_role',
       'public.get_shard_data_import_reconciliation(uuid,text,text)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'worker reconciliation RPC privilege boundary is incorrect';
  END IF;
END;
$keyset_manifest$;

ROLLBACK;
SELECT 'worker physical primary-key fingerprints and RPC privileges passed' AS result;

       OR coalesce(item.value->>'row_count','') !~ '^[0-9]+
  ) THEN
    RAISE EXCEPTION 'every physical table must include a valid count and SHA-256 fingerprint';
  END IF;

  IF has_function_privilege(
       'anon',
       'public.get_shard_data_import_reconciliation(uuid,text,text)',
       'EXECUTE'
     )
     OR has_function_privilege(
       'authenticated',
       'public.get_shard_data_import_reconciliation(uuid,text,text)',
       'EXECUTE'
     )
     OR NOT has_function_privilege(
       'service_role',
       'public.get_shard_data_import_reconciliation(uuid,text,text)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'worker reconciliation RPC privilege boundary is incorrect';
  END IF;
END;
$keyset_manifest$;

ROLLBACK;
SELECT 'worker physical primary-key fingerprints and RPC privileges passed' AS result;

  ) THEN
    RAISE EXCEPTION 'every physical table must include a valid count and SHA-256 fingerprint';
  END IF;

  IF has_function_privilege(
       'anon',
       'public.get_shard_data_import_reconciliation(uuid,text,text)',
       'EXECUTE'
     )
     OR has_function_privilege(
       'authenticated',
       'public.get_shard_data_import_reconciliation(uuid,text,text)',
       'EXECUTE'
     )
     OR NOT has_function_privilege(
       'service_role',
       'public.get_shard_data_import_reconciliation(uuid,text,text)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'worker reconciliation RPC privilege boundary is incorrect';
  END IF;
END;
$keyset_manifest$;

ROLLBACK;
SELECT 'worker physical primary-key fingerprints and RPC privileges passed' AS result;
