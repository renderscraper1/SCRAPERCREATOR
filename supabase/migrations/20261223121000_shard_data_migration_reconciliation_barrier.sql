SET lock_timeout = '1500ms';
SET statement_timeout = '60s';

ALTER TABLE public.shard_data_migration_runs
  ADD COLUMN IF NOT EXISTS reconciliation_verified_at timestamptz,
  ADD COLUMN IF NOT EXISTS reconciliation_manifest jsonb;

CREATE OR REPLACE FUNCTION public.export_shard_data_migration_batch(
  p_run_id uuid,
  p_lease_token uuid,
  p_shard_id text,
  p_table_name text,
  p_after_cursor text DEFAULT NULL,
  p_limit integer DEFAULT 250
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, extensions'
AS $function$
DECLARE
  v_pk_field text;
  v_pk_type text;
  v_domain_expr text;
  v_membership text;
  v_cursor_predicate text;
  v_row_expr text;
  v_sql text;
  v_rows jsonb;
  v_count integer;
  v_next_cursor text;
  v_digest text;
  v_bucket integer;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'migration_batch_limit_out_of_range';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.shard_data_migration_runs
    WHERE run_id=p_run_id AND lease_token=p_lease_token
      AND lease_until > now() AND status='copying'
  ) THEN
    RAISE EXCEPTION 'migration_run_lease_invalid';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.shard_data_migration_progress p
    WHERE p.run_id=p_run_id AND p.shard_id=p_shard_id
      AND p.table_name=p_table_name AND NOT p.is_complete
  ) THEN
    RAISE EXCEPTION 'migration_progress_not_pending';
  END IF;

  IF p_table_name = ANY(ARRAY['site_profiles','site_catalog_profiles','site_crawl_jobs']) THEN
    v_pk_field := 'domain';
    v_pk_type := 'text';
    v_domain_expr := 't.domain';
    v_cursor_predicate := '($3 IS NULL OR t.domain > $3)';
    v_row_expr := 'to_jsonb(t)';
  ELSIF p_table_name = 'site_categories' OR p_table_name = 'site_category_pages'
     OR p_table_name = 'site_crawl_candidates' OR p_table_name = 'product_extractions'
     OR p_table_name = 'product_extraction_queue' OR p_table_name = 'product_enrichment_queue' THEN
    v_pk_field := 'id';
    v_pk_type := 'uuid';
    v_cursor_predicate := '($3 IS NULL OR t.id > $3::uuid)';
    v_row_expr := 'to_jsonb(t)';
    IF p_table_name = 'product_extraction_queue' THEN
      v_domain_expr := 'public.product_extraction_queue_domain(t.url)';
    ELSE
      v_domain_expr := 't.domain';
    END IF;
    IF p_table_name = 'product_extractions' THEN
      -- Keep NUMERIC(14,4) price precision intact across JavaScript JSON serialization.
      -- jsonb_populate_recordset on the worker casts this decimal text back to NUMERIC.
      v_row_expr := 'to_jsonb(t) || jsonb_build_object(''price'', CASE WHEN t.price IS NULL THEN NULL ELSE to_jsonb(t.price::text) END, ''confidence'', to_jsonb(t.confidence::text), ''global_product_id'',NULL,''identity_candidate_id'',NULL,''identity_status'',''unmatched'',''identity_confidence'',0)';
    END IF;
  ELSIF p_table_name = 'product_extraction_runs' THEN
    v_pk_field := 'id';
    v_pk_type := 'bigint';
    v_domain_expr := 't.domain';
    v_cursor_predicate := '($3 IS NULL OR t.id > $3::bigint)';
    v_row_expr := 'to_jsonb(t)';
  ELSE
    RAISE EXCEPTION 'migration_table_not_allowlisted';
  END IF;

  -- Include www/non-www aliases and late aliases of already-assigned domains.
  -- EXISTS keeps one source row per primary key even when assignments contain aliases.
  v_membership :=
    'EXISTS (
      SELECT 1
      FROM public.shard_data_migration_domain_assignments a
      WHERE a.run_id = $1
        AND a.shard_id = $2
        AND a.canonical_domain =
          lower(regexp_replace(btrim((' || v_domain_expr || ')::text), ''^www[.]'', ''''))
    )';

  v_sql := format(
    'SELECT COALESCE(jsonb_agg(q.row_data ORDER BY q.cursor_key), ''[]''::jsonb)
     FROM (
       SELECT %1$s AS row_data, %2$s::text AS cursor_key
       FROM public.%3$I t
       WHERE %4$s AND %5$s
       ORDER BY %2$s
       LIMIT $4
     ) q',
    v_row_expr,v_pk_field,p_table_name,v_membership,v_cursor_predicate
  );
  EXECUTE v_sql INTO v_rows USING p_run_id,p_shard_id,p_after_cursor,p_limit;

  v_count := jsonb_array_length(v_rows);
  IF v_count > 0 THEN
    v_next_cursor := v_rows -> (v_count-1) ->> v_pk_field;
  ELSE
    v_next_cursor := p_after_cursor;
  END IF;
  v_digest := encode(extensions.digest(convert_to(v_rows::text,'UTF8'),'sha256'),'hex');

  RETURN jsonb_build_object(
    'run_id',p_run_id,
    'shard_id',p_shard_id,
    'table_name',p_table_name,
    'after_cursor',p_after_cursor,
    'next_cursor',v_next_cursor,
    'row_count',v_count,
    'done',v_count < p_limit,
    'payload_sha256',v_digest,
    'rows',v_rows
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.advance_shard_data_migration_progress(
  p_run_id uuid,
  p_lease_token uuid,
  p_shard_id text,
  p_table_name text,
  p_after_cursor text,
  p_next_cursor text,
  p_batch_id uuid,
  p_payload_sha256 text,
  p_row_count integer,
  p_done boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public'
AS $function$
DECLARE v_progress public.shard_data_migration_progress%ROWTYPE;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.shard_data_migration_runs
    WHERE run_id=p_run_id AND lease_token=p_lease_token
      AND lease_until > now() AND status='copying'
  ) THEN
    RAISE EXCEPTION 'migration_run_lease_invalid';
  END IF;

  SELECT * INTO v_progress
  FROM public.shard_data_migration_progress
  WHERE run_id=p_run_id AND shard_id=p_shard_id AND table_name=p_table_name
  FOR UPDATE;
  IF NOT FOUND OR v_progress.is_complete
     OR v_progress.last_cursor IS DISTINCT FROM p_after_cursor THEN
    RAISE EXCEPTION 'migration_progress_cursor_conflict';
  END IF;

  IF p_row_count < 0 OR p_row_count > 500 THEN
    RAISE EXCEPTION 'migration_batch_row_count_invalid';
  END IF;

  IF p_row_count > 0 THEN
    IF p_batch_id IS NULL OR p_payload_sha256 !~ '^[0-9a-f]{64}$' THEN
      RAISE EXCEPTION 'migration_batch_receipt_invalid';
    END IF;
    INSERT INTO public.shard_data_migration_batches(
      run_id,shard_id,table_name,batch_id,payload_sha256,row_count
    ) VALUES (
      p_run_id,p_shard_id,p_table_name,p_batch_id,p_payload_sha256,p_row_count
    )
    ON CONFLICT(run_id,shard_id,table_name,batch_id) DO NOTHING;
  END IF;

  UPDATE public.shard_data_migration_progress
  SET last_cursor=coalesce(p_next_cursor,last_cursor),
      rows_exported=rows_exported+p_row_count,
      batches_completed=batches_completed+CASE WHEN p_row_count>0 THEN 1 ELSE 0 END,
      is_complete=p_done,
      last_error=NULL,
      updated_at=now()
  WHERE run_id=p_run_id AND shard_id=p_shard_id AND table_name=p_table_name;

  RETURN jsonb_build_object(
    'advanced',true,'row_count',p_row_count,'done',p_done,
    'next_cursor',p_next_cursor
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.release_shard_data_migration_run(
  p_run_id uuid,
  p_lease_token uuid,
  p_error text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public'
AS $function$
BEGIN
  UPDATE public.shard_data_migration_runs
  SET lease_token=NULL,lease_until=NULL,
      last_error=left(p_error,2000),updated_at=now()
  WHERE run_id=p_run_id AND lease_token=p_lease_token AND status='copying';
  RETURN FOUND;
END;
$function$;



CREATE OR REPLACE FUNCTION public.confirm_shard_data_migration_reconciliation(
  p_run_id uuid,
  p_lease_token uuid,
  p_worker_manifests jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, extensions'
AS $function$
DECLARE
  v_run public.shard_data_migration_runs%ROWTYPE;
  v_progress record;
  v_worker jsonb;
  v_receipt jsonb;
  v_target_ref text;
  v_source_batches bigint;
  v_source_rows bigint;
  v_source_hash text;
  v_current_rows bigint;
  v_domain_expr text;
  v_normalized_expr text;
  v_sql text;
  v_unassigned_rows bigint;
  v_table_name text;
  v_worker_count integer;
  v_worker_unique integer;
  v_receipt_count integer;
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

  IF v_worker_count <> (SELECT count(*) FROM public.shard_data_migration_targets)
     OR v_worker_unique <> v_worker_count THEN
    RETURN jsonb_build_object(
      'verified',false,'reason','worker_manifest_count_mismatch',
      'expected',(SELECT count(*) FROM public.shard_data_migration_targets),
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
     <> (SELECT count(*) FROM public.shard_data_migration_targets) * 10 THEN
    RETURN jsonb_build_object('verified',false,'reason','copy_progress_task_count_mismatch');
  END IF;

  -- Each worker must identify both its target project and the one source project.
  FOR v_worker IN SELECT value FROM jsonb_array_elements(p_worker_manifests)
  LOOP
    SELECT t.project_ref
    INTO v_target_ref
    FROM public.shard_data_migration_targets t
    WHERE t.shard_id = v_worker->>'shard_id'
      AND t.enabled = true;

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
  END LOOP;

  -- Compare every coordinator receipt sequence against the transactional worker
  -- receipt sequence (batch count, row count, and SHA-256 over ordered receipts).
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

    SELECT
      count(*)::bigint,
      coalesce(sum(b.row_count),0)::bigint,
      encode(
        extensions.digest(
          convert_to(
            coalesce(
              string_agg(
                b.batch_id::text || ':' || b.payload_sha256 || ':' || b.row_count::text,
                E'\n' ORDER BY b.batch_id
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

    IF v_progress.table_name = 'product_extraction_queue' THEN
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
         AND EXISTS (
           SELECT 1
           FROM public.shard_data_migration_domain_assignments a
           WHERE a.run_id = $1
             AND a.shard_id = $2
             AND a.canonical_domain = %3$s
         )',
      v_progress.table_name,
      v_domain_expr,
      v_normalized_expr
    );
    EXECUTE v_sql INTO v_current_rows USING p_run_id, v_progress.shard_id;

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


CREATE OR REPLACE FUNCTION public.complete_shard_data_migration_run(
  p_run_id uuid,
  p_lease_token uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public'
AS $function$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM public.shard_data_migration_progress
    WHERE run_id = p_run_id AND NOT is_complete
  ) THEN
    RETURN false;
  END IF;

  UPDATE public.shard_data_migration_runs
  SET status = 'completed',
      completed_at = now(),
      lease_token = NULL,
      lease_until = NULL,
      last_error = NULL,
      updated_at = now()
  WHERE run_id = p_run_id
    AND lease_token = p_lease_token
    AND status = 'copying'
    AND reconciliation_required = false
    AND reconciliation_verified_at IS NOT NULL
    AND jsonb_typeof(reconciliation_manifest) = 'array'
    AND jsonb_array_length(reconciliation_manifest) = (
      SELECT count(*) FROM public.shard_data_migration_targets WHERE enabled = true
    );
  RETURN FOUND;
END;
$function$;


REVOKE ALL ON FUNCTION public.export_shard_data_migration_batch(uuid,uuid,text,text,text,integer)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.confirm_shard_data_migration_reconciliation(uuid,uuid,jsonb)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.complete_shard_data_migration_run(uuid,uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.export_shard_data_migration_batch(uuid,uuid,text,text,text,integer)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.confirm_shard_data_migration_reconciliation(uuid,uuid,jsonb)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.complete_shard_data_migration_run(uuid,uuid)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
