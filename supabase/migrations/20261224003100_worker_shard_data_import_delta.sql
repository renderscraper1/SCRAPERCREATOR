SET lock_timeout = '1500ms';
SET statement_timeout = '30s';

CREATE OR REPLACE FUNCTION public.apply_shard_data_import_delta_batch(
  p_run_id uuid,
  p_shard_id text,
  p_source_project_ref text,
  p_table_name text,
  p_batch_id uuid,
  p_rows jsonb,
  p_delete_keys jsonb,
  p_payload_sha256 text,
  p_event_count integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private, extensions'
AS $function$
DECLARE
  v_existing private.shard_data_import_receipts%ROWTYPE;
  v_columns text;
  v_updates text;
  v_pk_columns text;
  v_pk_column_count integer;
  v_pk_field text;
  v_conflict_action text;
  v_identity_override text := '';
  v_upserted integer := 0;
  v_deleted integer := 0;
  v_total integer := 0;
  v_allowed boolean;
  v_current_shard text;
BEGIN
  IF p_run_id IS NULL OR p_batch_id IS NULL OR p_shard_id IS NULL
     OR p_source_project_ref !~ '^[a-z0-9]{20}$'
     OR p_payload_sha256 !~ '^[0-9a-f]{64}$'
     OR p_event_count IS NULL OR p_event_count < 1 OR p_event_count > 250
     OR jsonb_typeof(p_rows) <> 'array'
     OR jsonb_typeof(p_delete_keys) <> 'array'
     OR jsonb_array_length(p_rows) + jsonb_array_length(p_delete_keys) <> p_event_count
     OR (jsonb_array_length(p_rows)=0 AND jsonb_array_length(p_delete_keys)=0) THEN
    RAISE EXCEPTION 'invalid_delta_import_batch_metadata';
  END IF;

  v_allowed := p_table_name = ANY (ARRAY[
    'site_profiles','site_catalog_profiles','site_crawl_jobs',
    'site_categories','site_crawl_candidates','site_category_pages',
    'product_extractions','product_extraction_runs',
    'product_extraction_queue','product_enrichment_queue'
  ]);
  IF NOT v_allowed THEN
    RAISE EXCEPTION 'delta_import_table_not_allowlisted';
  END IF;

  SELECT shard_id INTO v_current_shard
  FROM private.scraper_worker_runtime
  WHERE singleton FOR UPDATE;
  IF v_current_shard IS NOT NULL AND v_current_shard <> p_shard_id THEN
    RAISE EXCEPTION 'worker_shard_identity_mismatch';
  END IF;
  UPDATE private.scraper_worker_runtime
  SET shard_id=p_shard_id,updated_at=now()
  WHERE singleton AND shard_id IS NULL;

  SELECT * INTO v_existing
  FROM private.shard_data_import_receipts
  WHERE run_id=p_run_id AND shard_id=p_shard_id
    AND table_name=p_table_name AND batch_id=p_batch_id;
  IF FOUND THEN
    IF v_existing.payload_sha256 <> p_payload_sha256
       OR v_existing.row_count <> p_event_count
       OR v_existing.source_project_ref <> p_source_project_ref THEN
      RAISE EXCEPTION 'delta_batch_id_reused_with_different_payload';
    END IF;
    RETURN jsonb_build_object(
      'applied',true,'already_applied',true,'batch_id',p_batch_id,
      'table_name',p_table_name,'row_count',v_existing.row_count,
      'rows_affected',v_existing.rows_affected,'payload_sha256',v_existing.payload_sha256
    );
  END IF;

  SELECT
    string_agg(format('%I',a.attname),', ' ORDER BY a.attnum),
    string_agg(format('%1$I = EXCLUDED.%1$I',a.attname),', ' ORDER BY a.attnum)
      FILTER (
        WHERE NOT a.attisdropped AND a.attgenerated=''
          AND a.attidentity=''
          AND NOT EXISTS (
            SELECT 1 FROM pg_index pk
            CROSS JOIN LATERAL unnest(pk.indkey) AS key_col(attnum)
            WHERE pk.indrelid=a.attrelid AND pk.indisprimary AND key_col.attnum=a.attnum
          )
      ),
    (SELECT string_agg(format('%I',pa.attname),', ' ORDER BY k.ordinality)
     FROM pg_index pi
     CROSS JOIN LATERAL unnest(pi.indkey) WITH ORDINALITY AS k(attnum,ordinality)
     JOIN pg_attribute pa ON pa.attrelid=pi.indrelid AND pa.attnum=k.attnum
     WHERE pi.indrelid=a.attrelid AND pi.indisprimary),
    (SELECT count(*) FROM pg_index pi
     CROSS JOIN LATERAL unnest(pi.indkey) AS k(attnum)
     WHERE pi.indrelid=a.attrelid AND pi.indisprimary)
  INTO v_columns,v_updates,v_pk_columns,v_pk_column_count
  FROM pg_attribute a
  WHERE a.attrelid=format('public.%I',p_table_name)::regclass
    AND a.attnum>0 AND NOT a.attisdropped AND a.attgenerated=''
  GROUP BY a.attrelid;

  IF v_columns IS NULL OR v_pk_columns IS NULL OR v_pk_column_count <> 1 THEN
    RAISE EXCEPTION 'delta_import_requires_single_primary_key';
  END IF;
  v_pk_field := replace(v_pk_columns,'"','');

  v_conflict_action := CASE
    WHEN v_updates IS NULL THEN ' DO NOTHING'
    ELSE format(' DO UPDATE SET %s',v_updates)
  END;
  IF p_table_name='product_extraction_runs' THEN
    v_identity_override := ' OVERRIDING SYSTEM VALUE';
  END IF;

  PERFORM set_config('app.shard_data_import','on',true);

  IF jsonb_array_length(p_rows)>0 THEN
    EXECUTE format(
      'INSERT INTO public.%1$I (%2$s)%3$s
       SELECT (jsonb_populate_recordset(NULL::public.%1$I,$1)).*
       ON CONFLICT (%4$s)%5$s',
      p_table_name,v_columns,v_identity_override,v_pk_columns,v_conflict_action
    ) USING p_rows;
    GET DIAGNOSTICS v_upserted = ROW_COUNT;
  END IF;

  IF jsonb_array_length(p_delete_keys)>0 THEN
    EXECUTE format(
      'DELETE FROM public.%1$I t
       USING jsonb_array_elements_text($1) AS k(value)
       WHERE t.%2$I::text=k.value',
      p_table_name,v_pk_field
    ) USING p_delete_keys;
    GET DIAGNOSTICS v_deleted = ROW_COUNT;
  END IF;

  v_total := v_upserted + v_deleted;

  INSERT INTO private.shard_data_import_receipts(
    run_id,shard_id,source_project_ref,table_name,batch_id,
    payload_sha256,row_count,rows_affected
  ) VALUES (
    p_run_id,p_shard_id,p_source_project_ref,p_table_name,p_batch_id,
    p_payload_sha256,p_event_count,v_total
  );

  RETURN jsonb_build_object(
    'applied',true,'already_applied',false,'batch_id',p_batch_id,
    'table_name',p_table_name,'row_count',p_event_count,
    'rows_affected',v_total,'upserted',v_upserted,'deleted',v_deleted,
    'payload_sha256',p_payload_sha256
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_shard_data_import_reconciliation(
  p_run_id uuid,
  p_shard_id text,
  p_source_project_ref text
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private, extensions'
AS $function$
WITH allowed_tables(table_name) AS (
  VALUES
    ('site_profiles'::text),
    ('site_catalog_profiles'::text),
    ('site_crawl_jobs'::text),
    ('site_categories'::text),
    ('site_category_pages'::text),
    ('site_crawl_candidates'::text),
    ('product_extractions'::text),
    ('product_extraction_runs'::text),
    ('product_extraction_queue'::text),
    ('product_enrichment_queue'::text)
),
receipt_summary AS (
  SELECT
    allowed_tables.table_name,
    count(r.batch_id)::bigint AS batch_count,
    coalesce(sum(r.row_count),0)::bigint AS rows_exported,
    encode(
      extensions.digest(
        convert_to(
          coalesce(
            string_agg(
              r.batch_id::text || ':' || r.payload_sha256 || ':' || r.row_count::text,
              E'\n' ORDER BY r.batch_id
            ),
            ''
          ),
          'UTF8'
        ),
        'sha256'
      ),
      'hex'
    ) AS receipt_sha256
  FROM allowed_tables
  LEFT JOIN private.shard_data_import_receipts r
    ON r.run_id = p_run_id
   AND r.shard_id = p_shard_id
   AND r.source_project_ref = p_source_project_ref
   AND r.table_name = allowed_tables.table_name
  GROUP BY allowed_tables.table_name
),
current_rows AS (
  SELECT table_name,row_count
  FROM (
    SELECT 'site_profiles'::text AS table_name,count(*)::bigint AS row_count FROM public.site_profiles
    UNION ALL SELECT 'site_catalog_profiles',count(*)::bigint FROM public.site_catalog_profiles
    UNION ALL SELECT 'site_crawl_jobs',count(*)::bigint FROM public.site_crawl_jobs
    UNION ALL SELECT 'site_categories',count(*)::bigint FROM public.site_categories
    UNION ALL SELECT 'site_category_pages',count(*)::bigint FROM public.site_category_pages
    UNION ALL SELECT 'site_crawl_candidates',count(*)::bigint FROM public.site_crawl_candidates
    UNION ALL SELECT 'product_extractions',count(*)::bigint FROM public.product_extractions
    UNION ALL SELECT 'product_extraction_runs',count(*)::bigint FROM public.product_extraction_runs
    UNION ALL SELECT 'product_extraction_queue',count(*)::bigint FROM public.product_extraction_queue
    UNION ALL SELECT 'product_enrichment_queue',count(*)::bigint FROM public.product_enrichment_queue
  ) c
)
SELECT jsonb_build_object(
  'run_id',p_run_id,
  'shard_id',p_shard_id,
  'source_project_ref',p_source_project_ref,
  'receipts',coalesce(
    (SELECT jsonb_agg(jsonb_build_object(
       'table_name',receipt_summary.table_name,
       'batch_count',receipt_summary.batch_count,
       'rows_exported',receipt_summary.rows_exported,
       'receipt_sha256',receipt_summary.receipt_sha256
     ) ORDER BY receipt_summary.table_name) FROM receipt_summary),
    '[]'::jsonb
  ),
  'current_rows',coalesce(
    (SELECT jsonb_agg(jsonb_build_object(
       'table_name',current_rows.table_name,'row_count',current_rows.row_count
     ) ORDER BY current_rows.table_name) FROM current_rows),
    '[]'::jsonb
  )
);
$function$;

REVOKE ALL ON FUNCTION public.apply_shard_data_import_delta_batch(uuid,text,text,text,uuid,jsonb,jsonb,text,integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_shard_data_import_delta_batch(uuid,text,text,text,uuid,jsonb,jsonb,text,integer)
  TO service_role;

REVOKE ALL ON FUNCTION public.get_shard_data_import_reconciliation(uuid,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_shard_data_import_reconciliation(uuid,text,text)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
