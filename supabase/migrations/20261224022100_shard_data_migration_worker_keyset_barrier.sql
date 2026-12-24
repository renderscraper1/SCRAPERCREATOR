-- Require physical worker primary-key parity before the coordinator can
-- declare a copied shard reconciled. Receipts alone cannot detect orphan rows
-- left by older cancelled runs when an UPSERT cannot remove deleted source keys.
SET lock_timeout = '1500ms';
SET statement_timeout = '60s';

CREATE OR REPLACE FUNCTION public.confirm_shard_data_migration_reconciliation(
  p_run_id uuid,
  p_lease_token uuid,
  p_worker_manifests jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, extensions'
SET statement_timeout = '60s'
AS $function$
DECLARE
  v_run public.shard_data_migration_runs%ROWTYPE;
  v_progress record;
  v_worker jsonb;
  v_receipt jsonb;
  v_physical jsonb;
  v_target_ref text;
  v_source_batches bigint;
  v_source_rows bigint;
  v_source_hash text;
  v_current_rows bigint;
  v_worker_physical_rows bigint;
  v_source_key_hash text;
  v_worker_key_hash text;
  v_pk_field text;
  v_domain_expr text;
  v_normalized_expr text;
  v_sql text;
  v_unassigned_rows bigint;
  v_table_name text;
  v_worker_count integer;
  v_worker_unique integer;
  v_receipt_count integer;
  v_physical_count integer;
BEGIN
  SELECT *
  INTO v_run
  FROM public.shard_data_migration_runs
  WHERE run_id = p_run_id
    AND lease_token = p_lease_token
    AND lease_until > now()
    AND status = 'copying'
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('verified',false,'reason','migration_run_lease_invalid');
  END IF;

  IF jsonb_typeof(p_worker_manifests) IS DISTINCT FROM 'array' THEN
    RETURN jsonb_build_object('verified',false,'reason','worker_manifests_array_required');
  END IF;

  SELECT count(*), count(DISTINCT value->>'shard_id')
  INTO v_worker_count, v_worker_unique
  FROM jsonb_array_elements(p_worker_manifests);

  IF v_worker_count <> (SELECT count(*) FROM public.shard_data_migration_targets WHERE enabled = true)
     OR v_worker_unique <> v_worker_count THEN
    RETURN jsonb_build_object(
      'verified',false,'reason','worker_manifest_count_mismatch',
      'expected',(SELECT count(*) FROM public.shard_data_migration_targets WHERE enabled = true),
      'received',v_worker_count,
      'unique_shards',v_worker_unique
    );
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.shard_data_migration_progress p
    WHERE p.run_id = p_run_id
      AND NOT p.is_complete
  ) THEN
    RETURN jsonb_build_object('verified',false,'reason','copy_progress_incomplete');
  END IF;

  IF (SELECT count(*) FROM public.shard_data_migration_progress WHERE run_id = p_run_id)
     <> (SELECT count(*) FROM public.shard_data_migration_targets WHERE enabled = true) * 10 THEN
    RETURN jsonb_build_object('verified',false,'reason','copy_progress_task_count_mismatch');
  END IF;

  -- Every manifest must have ten receipts and ten independently measured
  -- physical table fingerprints. A missing fingerprint is never interpreted
  -- as an empty table.
  FOR v_worker IN SELECT value FROM jsonb_array_elements(p_worker_manifests)
  LOOP
    SELECT t.project_ref
    INTO v_target_ref
    FROM public.shard_data_migration_targets t
    WHERE t.shard_id = v_worker->>'shard_id'
      AND t.enabled = true;

    IF v_worker->>'run_id' IS DISTINCT FROM p_run_id::text THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_run_id_mismatch',
        'shard_id',v_worker->>'shard_id',
        'worker_run_id',v_worker->>'run_id'
      );
    END IF;

    IF v_target_ref IS NULL
       OR v_target_ref IS DISTINCT FROM v_worker->>'project_ref'
       OR v_run.source_project_ref IS DISTINCT FROM v_worker->>'source_project_ref' THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_project_or_source_mismatch',
        'shard_id',v_worker->>'shard_id'
      );
    END IF;

    IF jsonb_typeof(v_worker->'receipts') IS DISTINCT FROM 'array'
       OR jsonb_array_length(v_worker->'receipts') <> 10 THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_receipt_table_count_mismatch',
        'shard_id',v_worker->>'shard_id'
      );
    END IF;

    SELECT count(DISTINCT value->>'table_name')
    INTO v_receipt_count
    FROM jsonb_array_elements(v_worker->'receipts');

    IF v_receipt_count <> 10 THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_receipt_table_duplicates',
        'shard_id',v_worker->>'shard_id'
      );
    END IF;

    IF jsonb_typeof(v_worker->'current_rows') IS DISTINCT FROM 'array'
       OR jsonb_array_length(v_worker->'current_rows') <> 10 THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_physical_table_count_mismatch',
        'shard_id',v_worker->>'shard_id'
      );
    END IF;

    SELECT count(DISTINCT value->>'table_name')
    INTO v_physical_count
    FROM jsonb_array_elements(v_worker->'current_rows');

    IF v_physical_count <> 10 THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_physical_table_duplicates',
        'shard_id',v_worker->>'shard_id'
      );
    END IF;
  END LOOP;

  -- Compare coordinator receipts, source snapshot, and the actual physical
  -- primary-key set on each worker for every table and shard.
  FOR v_progress IN
    SELECT p.*
    FROM public.shard_data_migration_progress p
    WHERE p.run_id = p_run_id
    ORDER BY p.shard_id, p.table_order
  LOOP
    SELECT value
    INTO v_worker
    FROM jsonb_array_elements(p_worker_manifests)
    WHERE value->>'shard_id' = v_progress.shard_id;

    SELECT value
    INTO v_receipt
    FROM jsonb_array_elements(v_worker->'receipts')
    WHERE value->>'table_name' = v_progress.table_name;

    IF v_receipt IS NULL THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_receipt_missing',
        'shard_id',v_progress.shard_id,
        'table_name',v_progress.table_name
      );
    END IF;

    SELECT value
    INTO v_physical
    FROM jsonb_array_elements(v_worker->'current_rows')
    WHERE value->>'table_name' = v_progress.table_name;

    IF v_physical IS NULL THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_physical_table_missing',
        'shard_id',v_progress.shard_id,
        'table_name',v_progress.table_name
      );
    END IF;

    v_worker_key_hash := v_physical->>'primary_key_sha256';
    IF coalesce(v_physical->>'row_count','') !~ '^[0-9]+$'
       OR v_worker_key_hash !~ '^[0-9a-f]{64}$' THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_physical_fingerprint_invalid',
        'shard_id',v_progress.shard_id,
        'table_name',v_progress.table_name
      );
    END IF;
    v_worker_physical_rows := (v_physical->>'row_count')::bigint;

    SELECT
      count(*)::bigint,
      coalesce(sum(b.row_count),0)::bigint,
      encode(
        extensions.digest(
          convert_to(
            coalesce(
              string_agg(
                b.batch_id::text || ':' || b.payload_sha256 || ':' || b.row_count::text,
                chr(10) ORDER BY b.batch_id
              ),
              ''
            ),
            'UTF8'
          ),
          'sha256'
        ),
        'hex'
      )
    INTO v_source_batches, v_source_rows, v_source_hash
    FROM public.shard_data_migration_batches b
    WHERE b.run_id = p_run_id
      AND b.shard_id = v_progress.shard_id
      AND b.table_name = v_progress.table_name;

    IF v_source_batches <> v_progress.batches_completed
       OR v_source_rows <> v_progress.rows_exported
       OR (v_receipt->>'batch_count')::bigint IS DISTINCT FROM v_source_batches
       OR (v_receipt->>'rows_exported')::bigint IS DISTINCT FROM v_source_rows
       OR v_receipt->>'receipt_sha256' IS DISTINCT FROM v_source_hash THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_receipt_digest_mismatch',
        'shard_id',v_progress.shard_id,
        'table_name',v_progress.table_name,
        'coordinator_batches',v_source_batches,
        'worker_batches',v_receipt->>'batch_count',
        'coordinator_rows',v_source_rows,
        'worker_rows',v_receipt->>'rows_exported'
      );
    END IF;

    IF v_progress.table_name IN ('site_profiles','site_catalog_profiles','site_crawl_jobs') THEN
      v_pk_field := 'domain';
    ELSE
      v_pk_field := 'id';
    END IF;

    IF v_progress.table_name = 'product_extraction_queue' THEN
      v_domain_expr := 'public.product_extraction_queue_domain(t.url)';
    ELSE
      v_domain_expr := 't.domain';
    END IF;
    v_normalized_expr :=
      'lower(regexp_replace(btrim((' || v_domain_expr || ')::text), ''^www[.]'', ''''))';

    v_sql := format(
      'SELECT
         count(*)::bigint,
         encode(
           extensions.digest(
             convert_to(
               coalesce(
                 string_agg(
                   t.%1$I::text,
                   chr(10)
                   ORDER BY t.%1$I::text COLLATE "C"
                 ),
                 ''''
               ),
               ''UTF8''
             ),
             ''sha256''
           ),
           ''hex''
         )
       FROM public.%2$I t
       WHERE nullif(btrim((%3$s)::text), '''') IS NOT NULL
         AND %4$s <> ''unknown''
         AND EXISTS (
           SELECT 1
           FROM public.shard_data_migration_domain_assignments a
           WHERE a.run_id = $1
             AND a.shard_id = $2
             AND a.canonical_domain = %4$s
         )',
      v_pk_field,
      v_progress.table_name,
      v_domain_expr,
      v_normalized_expr
    );
    EXECUTE v_sql
    INTO v_current_rows, v_source_key_hash
    USING p_run_id, v_progress.shard_id;

    IF v_worker_physical_rows <> v_current_rows
       OR v_worker_key_hash IS DISTINCT FROM v_source_key_hash THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_physical_keyset_mismatch',
        'shard_id',v_progress.shard_id,
        'table_name',v_progress.table_name,
        'worker_physical_rows',v_worker_physical_rows,
        'source_rows',v_current_rows,
        'worker_primary_key_sha256',v_worker_key_hash,
        'source_primary_key_sha256',v_source_key_hash
      );
    END IF;

    IF v_current_rows <> v_progress.rows_exported THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','source_rows_changed_since_copy',
        'shard_id',v_progress.shard_id,
        'table_name',v_progress.table_name,
        'exported_rows',v_progress.rows_exported,
        'current_source_rows',v_current_rows
      );
    END IF;
  END LOOP;

  -- New domains after the assignment snapshot must remain a blocker.
  FOREACH v_table_name IN ARRAY ARRAY[
    'site_profiles','site_catalog_profiles','site_crawl_jobs',
    'site_categories','site_category_pages','site_crawl_candidates',
    'product_extractions','product_extraction_runs',
    'product_extraction_queue','product_enrichment_queue'
  ]
  LOOP
    IF v_table_name = 'product_extraction_queue' THEN
      v_domain_expr := 'public.product_extraction_queue_domain(t.url)';
    ELSE
      v_domain_expr := 't.domain';
    END IF;
    v_normalized_expr :=
      'lower(regexp_replace(btrim((' || v_domain_expr || ')::text), ''^www[.]'', ''''))';

    v_sql := format(
      'SELECT count(*)
       FROM public.%1$I t
       WHERE nullif(btrim((%2$s)::text), '''') IS NOT NULL
         AND %3$s <> ''unknown''
         AND NOT EXISTS (
           SELECT 1
           FROM public.shard_data_migration_domain_assignments a
           WHERE a.run_id = $1
             AND a.canonical_domain = %3$s
         )',
      v_table_name,
      v_domain_expr,
      v_normalized_expr
    );
    EXECUTE v_sql INTO v_unassigned_rows USING p_run_id;

    IF v_unassigned_rows > 0 THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','unassigned_source_domains_detected',
        'table_name',v_table_name,
        'rows',v_unassigned_rows
      );
    END IF;
  END LOOP;

  UPDATE public.shard_data_migration_runs
  SET reconciliation_required = false,
      reconciliation_verified_at = now(),
      reconciliation_manifest = p_worker_manifests,
      updated_at = now()
  WHERE run_id = p_run_id
    AND lease_token = p_lease_token
    AND status = 'copying';

  RETURN jsonb_build_object(
    'verified',true,
    'run_id',p_run_id,
    'verified_at',now(),
    'shards',v_worker_count,
    'tasks',(SELECT count(*) FROM public.shard_data_migration_progress WHERE run_id = p_run_id)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.confirm_shard_data_migration_reconciliation(uuid,uuid,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_shard_data_migration_reconciliation(uuid,uuid,jsonb)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
