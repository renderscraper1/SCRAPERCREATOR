-- Consolidate the read-only migration status snapshot into one RPC and one
-- aggregate scan of the delta ledger. This avoids three parallel exact-count
-- requests through PostgREST while the coordinator database is under load.
CREATE OR REPLACE FUNCTION public.get_shard_data_migration_status_snapshot(
  p_run_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public'
AS $function$
DECLARE
  v_run jsonb;
  v_progress jsonb;
  v_targets jsonb;
  v_delta jsonb;
BEGIN
  SELECT jsonb_build_object(
    'run_id', r.run_id,
    'status', r.status,
    'source_project_ref', r.source_project_ref,
    'delta_capture_enabled', r.delta_capture_enabled,
    'reconciliation_required', r.reconciliation_required,
    'reconciliation_verified_at', r.reconciliation_verified_at,
    'last_error', r.last_error,
    'lease_until', r.lease_until
  )
  INTO v_run
  FROM public.shard_data_migration_runs r
  WHERE r.run_id = p_run_id;

  IF v_run IS NULL THEN
    RAISE EXCEPTION 'migration_run_not_found';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'shard_id', p.shard_id,
        'bucket_index', p.bucket_index,
        'table_name', p.table_name,
        'table_order', p.table_order,
        'last_cursor', p.last_cursor,
        'rows_exported', p.rows_exported,
        'batches_completed', p.batches_completed,
        'is_complete', p.is_complete,
        'last_error', p.last_error
      )
      ORDER BY p.table_order, p.bucket_index
    ),
    '[]'::jsonb
  )
  INTO v_progress
  FROM public.shard_data_migration_progress p
  WHERE p.run_id = p_run_id;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'shard_id', t.shard_id,
        'project_ref', t.project_ref,
        'project_url', t.project_url,
        'bucket_index', t.bucket_index
      )
      ORDER BY t.bucket_index
    ),
    '[]'::jsonb
  )
  INTO v_targets
  FROM public.shard_data_migration_targets t
  WHERE t.enabled = true;

  -- All four counters are calculated in one pass. In particular, avoid
  -- separate PostgREST count=exact requests for total and pending events.
  SELECT jsonb_build_object(
    'events_total', count(*)::bigint,
    'events_pending', count(*) FILTER (WHERE d.processed_at IS NULL)::bigint,
    'events_unassigned', count(*) FILTER (
      WHERE d.processed_at IS NULL AND d.shard_id IS NULL
    )::bigint
  )
  INTO v_delta
  FROM public.shard_data_migration_deltas d
  WHERE d.run_id = p_run_id;

  RETURN jsonb_build_object(
    'run', v_run,
    'progress', v_progress,
    'targets', v_targets,
    'delta', v_delta
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_shard_data_migration_status_snapshot(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_shard_data_migration_status_snapshot(uuid)
  TO service_role;
