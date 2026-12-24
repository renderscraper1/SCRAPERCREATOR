BEGIN;
-- A run with every progress cursor marked complete must still not be
-- terminal until the worker receipts and current source row counts reconcile.
DO $completion_barrier$
DECLARE
  v_test_run_id uuid := gen_random_uuid();
  v_test_lease uuid := gen_random_uuid();
  v_completed boolean;
  v_status text;
  v_reconciliation_required boolean;
BEGIN
  -- Keep this regression independent from the coordinator migration fixture:
  -- that fixture runs in its own transaction and intentionally rolls back.
  INSERT INTO public.shard_data_migration_runs(
    run_id,status,source_project_ref,assignment_seed,copy_started_at,
    reconciliation_required,source_domain_count,unknown_queue_rows,
    lease_token,lease_until
  ) VALUES (
    v_test_run_id,'copying','dqbutacrhqqdlvcaheuh',20261224,now(),
    true,0,0,v_test_lease,now()+interval '1 hour'
  );

  -- No incomplete progress rows exist for this synthetic run, so only the
  -- reconciliation barrier can prevent an unsafe completed status.
  v_completed := public.complete_shard_data_migration_run(v_test_run_id,v_test_lease);
  IF v_completed IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'run without reconciliation must not complete';
  END IF;

  SELECT status,reconciliation_required
  INTO v_status,v_reconciliation_required
  FROM public.shard_data_migration_runs
  WHERE run_id=v_test_run_id;

  IF v_status IS DISTINCT FROM 'copying'
     OR v_reconciliation_required IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'failed completion attempt changed reconciliation state';
  END IF;

  IF position(
       'a.canonical_domain' IN
       pg_get_functiondef('public.export_shard_data_migration_batch(uuid,uuid,text,text,text,integer)'::regprocedure)
     ) = 0 THEN
    RAISE EXCEPTION 'export must select source aliases by canonical domain';
  END IF;

  RAISE NOTICE 'shard copy completion remains blocked until receipt/source reconciliation';
END;
$completion_barrier$;

SELECT 'shard migration reconciliation barrier regression passed' AS result;
ROLLBACK;
