-- A run with every progress cursor marked complete must still not be
-- terminal until the worker receipts and current source row counts reconcile.
DO $completion_barrier$
DECLARE
  v_source public.shard_data_migration_runs%ROWTYPE;
  v_test_run_id uuid := gen_random_uuid();
  v_test_lease uuid := gen_random_uuid();
  v_completed boolean;
  v_status text;
  v_reconciliation_required boolean;
BEGIN
  SELECT *
  INTO v_source
  FROM public.shard_data_migration_runs
  ORDER BY created_at DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'coordinator migration test must prepare at least one run first';
  END IF;

  -- Clone the complete schema row but give the guard test its own run and lease.
  INSERT INTO public.shard_data_migration_runs
  SELECT (
    jsonb_populate_record(
      v_source,
      jsonb_build_object(
        'run_id',v_test_run_id,
        'status','copying',
        'lease_token',v_test_lease,
        'lease_until',now()+interval '1 hour',
        'reconciliation_required',true,
        'reconciliation_verified_at',null,
        'reconciliation_manifest',null,
        'completed_at',null,
        'last_error',null,
        'updated_at',now()
      )
    )
  ).*;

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
