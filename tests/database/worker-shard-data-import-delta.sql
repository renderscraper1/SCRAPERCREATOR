BEGIN;
DO $delta_import$
DECLARE
  v_run uuid := '77777777-7777-4777-8777-777777777777';
  v_batch uuid := '88888888-8888-4888-8888-888888888888';
  v_delete_batch uuid := '99999999-9999-4999-8999-999999999999';
  v_rows jsonb;
  v_delete_keys jsonb;
  v_result jsonb;
  v_manifest jsonb;
BEGIN
  INSERT INTO private.shard_data_import_tokens(shard_id,token_hash)
  VALUES (
    'worker-delta-test',
    encode(extensions.digest(convert_to('worker-delta-import-token','UTF8'),'sha256'),'hex')
  );

  v_rows := jsonb_build_array(jsonb_build_object(
    'domain','delta.example',
    'platform','delta-fixture',
    'verified_urls',1,
    'hints','{}'::jsonb,
    'ean_locations','[]'::jsonb,
    'updated_at',now()
  ));
  v_delete_keys := '[]'::jsonb;

  v_result := public.apply_shard_data_import_delta_batch(
    v_run,'worker-delta-test','dqbutacrhqqdlvcaheuh','site_profiles',
    v_batch,v_rows,v_delete_keys,repeat('a',64),1
  );
  IF v_result->>'applied' <> 'true' OR v_result->>'already_applied' <> 'false' THEN
    RAISE EXCEPTION 'first delta upsert did not apply: %',v_result;
  END IF;
  IF (SELECT platform FROM public.site_profiles WHERE domain='delta.example') <> 'delta-fixture' THEN
    RAISE EXCEPTION 'delta upsert did not write the source row';
  END IF;

  v_result := public.apply_shard_data_import_delta_batch(
    v_run,'worker-delta-test','dqbutacrhqqdlvcaheuh','site_profiles',
    v_batch,v_rows,v_delete_keys,repeat('a',64),1
  );
  IF v_result->>'already_applied' <> 'true' THEN
    RAISE EXCEPTION 'replayed delta upsert was not idempotent: %',v_result;
  END IF;
  IF (SELECT count(*) FROM public.site_profiles WHERE domain='delta.example') <> 1 THEN
    RAISE EXCEPTION 'delta upsert replay duplicated a row';
  END IF;

  v_rows := '[]'::jsonb;
  v_delete_keys := jsonb_build_array('delta.example');
  v_result := public.apply_shard_data_import_delta_batch(
    v_run,'worker-delta-test','dqbutacrhqqdlvcaheuh','site_profiles',
    v_delete_batch,v_rows,v_delete_keys,repeat('b',64),1
  );
  IF (v_result->>'deleted')::integer <> 1 THEN
    RAISE EXCEPTION 'delta delete did not remove exactly one row: %',v_result;
  END IF;
  IF EXISTS (SELECT 1 FROM public.site_profiles WHERE domain='delta.example') THEN
    RAISE EXCEPTION 'delta delete left a stale worker row';
  END IF;

  v_manifest := public.get_shard_data_import_reconciliation(
    v_run,'worker-delta-test','dqbutacrhqqdlvcaheuh'
  );
  IF jsonb_typeof(v_manifest->'current_rows') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_manifest->'current_rows') <> 10 THEN
    RAISE EXCEPTION 'worker manifest must include live counts for all ten tables: %',v_manifest;
  END IF;
  IF (
    SELECT (value->>'row_count')::bigint
    FROM jsonb_array_elements(v_manifest->'current_rows')
    WHERE value->>'table_name'='site_profiles'
  ) <> 0 THEN
    RAISE EXCEPTION 'worker current row count was not updated after delta delete';
  END IF;

  IF has_function_privilege(
       'anon',
       'public.apply_shard_data_import_delta_batch(uuid,text,text,text,uuid,jsonb,jsonb,text,integer)',
       'EXECUTE'
     )
     OR has_function_privilege(
       'authenticated',
       'public.apply_shard_data_import_delta_batch(uuid,text,text,text,uuid,jsonb,jsonb,text,integer)',
       'EXECUTE'
     )
     OR NOT has_function_privilege(
       'service_role',
       'public.apply_shard_data_import_delta_batch(uuid,text,text,text,uuid,jsonb,jsonb,text,integer)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'delta import RPC must be service_role-only';
  END IF;
END;
$delta_import$;
ROLLBACK;

SELECT 'worker delta upsert/delete, idempotency and live row-count manifest passed' AS result;
