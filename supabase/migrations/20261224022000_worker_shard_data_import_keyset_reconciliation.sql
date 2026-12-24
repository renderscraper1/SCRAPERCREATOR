-- Strengthen each worker reconciliation manifest with a deterministic
-- fingerprint of every physical primary key, not only the import receipts.
-- This detects rows left behind by earlier cancelled migration runs.
SET lock_timeout = '1500ms';
SET statement_timeout = '30s';

CREATE OR REPLACE FUNCTION public.get_shard_data_import_reconciliation(
  p_run_id uuid,
  p_shard_id text,
  p_source_project_ref text
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private, extensions'
SET statement_timeout = '60s'
AS $function$
DECLARE
  v_current_rows jsonb := '[]'::jsonb;
  v_table record;
  v_row_count bigint;
  v_primary_key_sha256 text;
BEGIN
  IF p_run_id IS NULL
     OR p_shard_id IS NULL
     OR p_source_project_ref IS NULL
     OR p_source_project_ref !~ '^[a-z0-9]{20}$' THEN
    RAISE EXCEPTION 'invalid_worker_reconciliation_identity';
  END IF;

  -- All ten tables are migration destinations. Their primary key names are
  -- fixed by the versioned worker schema and are never accepted from a caller.
  FOR v_table IN
    SELECT table_name, primary_key_column
    FROM (VALUES
      ('site_profiles'::text, 'domain'::text),
      ('site_catalog_profiles', 'domain'),
      ('site_crawl_jobs', 'domain'),
      ('site_categories', 'id'),
      ('site_category_pages', 'id'),
      ('site_crawl_candidates', 'id'),
      ('product_extractions', 'id'),
      ('product_extraction_runs', 'id'),
      ('product_extraction_queue', 'id'),
      ('product_enrichment_queue', 'id')
    ) AS allowed(table_name, primary_key_column)
  LOOP
    EXECUTE format(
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
       FROM public.%2$I t',
      v_table.primary_key_column,
      v_table.table_name
    )
    INTO v_row_count, v_primary_key_sha256;

    v_current_rows := v_current_rows || jsonb_build_array(
      jsonb_build_object(
        'table_name', v_table.table_name,
        'row_count', v_row_count,
        'primary_key_sha256', v_primary_key_sha256
      )
    );
  END LOOP;

  RETURN jsonb_build_object(
    'run_id', p_run_id,
    'shard_id', p_shard_id,
    'source_project_ref', p_source_project_ref,
    'receipts', coalesce((
      SELECT jsonb_agg(
        jsonb_build_object(
          'table_name', receipt_summary.table_name,
          'batch_count', receipt_summary.batch_count,
          'rows_exported', receipt_summary.rows_exported,
          'receipt_sha256', receipt_summary.receipt_sha256
        )
        ORDER BY receipt_summary.table_name
      )
      FROM (
        SELECT
          allowed_tables.table_name,
          count(r.batch_id)::bigint AS batch_count,
          coalesce(sum(r.row_count), 0)::bigint AS rows_exported,
          encode(
            extensions.digest(
              convert_to(
                coalesce(
                  string_agg(
                    r.batch_id::text || ':' || r.payload_sha256 || ':' || r.row_count::text,
                    chr(10) ORDER BY r.batch_id
                  ),
                  ''
                ),
                'UTF8'
              ),
              'sha256'
            ),
            'hex'
          ) AS receipt_sha256
        FROM (VALUES
          ('site_profiles'::text),
          ('site_catalog_profiles'),
          ('site_crawl_jobs'),
          ('site_categories'),
          ('site_category_pages'),
          ('site_crawl_candidates'),
          ('product_extractions'),
          ('product_extraction_runs'),
          ('product_extraction_queue'),
          ('product_enrichment_queue')
        ) AS allowed_tables(table_name)
        LEFT JOIN private.shard_data_import_receipts r
          ON r.run_id = p_run_id
         AND r.shard_id = p_shard_id
         AND r.source_project_ref = p_source_project_ref
         AND r.table_name = allowed_tables.table_name
        GROUP BY allowed_tables.table_name
      ) receipt_summary
    ), '[]'::jsonb),
    'current_rows', v_current_rows
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_shard_data_import_reconciliation(uuid,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_shard_data_import_reconciliation(uuid,text,text)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
