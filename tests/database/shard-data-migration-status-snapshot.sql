BEGIN;

DO $test$
DECLARE
  v_run uuid;
  v_report jsonb;
BEGIN
  INSERT INTO public.shard_data_migration_targets(
    shard_id,project_ref,project_url,bucket_index,import_token_secret_name
  ) VALUES
    ('worker-8991','aaaaaaaaaaaaaaaaaaaa','https://aaaaaaaaaaaaaaaaaaaa.supabase.co',0,'test_status_8991'),
    ('worker-9991','bbbbbbbbbbbbbbbbbbbb','https://bbbbbbbbbbbbbbbbbbbb.supabase.co',1,'test_status_9991'),
    ('worker-7991','cccccccccccccccccccc','https://cccccccccccccccccccc.supabase.co',2,'test_status_7991'),
    ('worker-6991','dddddddddddddddddddd','https://dddddddddddddddddddd.supabase.co',3,'test_status_6991');

  INSERT INTO public.shard_data_migration_runs(
    status,source_project_ref,assignment_seed
  ) VALUES ('copying','dqbutacrhqqdlvcaheuh',1)
  RETURNING run_id INTO v_run;

  INSERT INTO public.shard_data_migration_progress(
    run_id,shard_id,bucket_index,table_name,table_order,last_cursor,
    rows_exported,batches_completed,is_complete
  ) VALUES (
    v_run,'worker-8991',0,'site_profiles',1,NULL,0,0,false
  );

  -- Even with a pending ledger event, this bounded status RPC must not return
  -- a fabricated zero or query the delta ledger for an exact count.
  INSERT INTO public.shard_data_migration_deltas(
    run_id,table_name,primary_key,operation,canonical_domain
  ) VALUES (v_run,'site_profiles','example.test','upsert','example.test');

  v_report := public.get_shard_data_migration_status_snapshot(v_run);

  IF v_report->'run'->>'run_id' <> v_run::text THEN
    RAISE EXCEPTION 'status snapshot returned the wrong run';
  END IF;
  IF v_report->'run'->>'status' <> 'copying' THEN
    RAISE EXCEPTION 'status snapshot returned the wrong run status';
  END IF;
  IF jsonb_array_length(v_report->'progress') <> 1 THEN
    RAISE EXCEPTION 'status snapshot should return one progress row';
  END IF;
  IF jsonb_array_length(v_report->'targets') <> 4 THEN
    RAISE EXCEPTION 'status snapshot should return four enabled targets';
  END IF;
  IF v_report->'delta'->>'available' <> 'false' THEN
    RAISE EXCEPTION 'delta metrics must be marked unavailable';
  END IF;
  IF v_report->'delta' ? 'events_total'
     OR v_report->'delta' ? 'events_pending'
     OR v_report->'delta' ? 'events_unassigned' THEN
    RAISE EXCEPTION 'unmeasured delta counters must not be represented as numeric values';
  END IF;

  IF has_function_privilege('anon',
       'public.get_shard_data_migration_status_snapshot(uuid)','EXECUTE')
     OR has_function_privilege('authenticated',
       'public.get_shard_data_migration_status_snapshot(uuid)','EXECUTE')
     OR NOT has_function_privilege('service_role',
       'public.get_shard_data_migration_status_snapshot(uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'status snapshot RPC privilege boundary is incorrect';
  END IF;
END;
$test$;

ROLLBACK;
SELECT 'bounded migration status snapshot and service-role-only privilege checks passed' AS result;
