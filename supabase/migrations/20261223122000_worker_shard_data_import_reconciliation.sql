SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

CREATE OR REPLACE FUNCTION private.get_shard_data_import_reconciliation(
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
)
SELECT jsonb_build_object(
  'run_id',p_run_id,
  'shard_id',p_shard_id,
  'source_project_ref',p_source_project_ref,
  'receipts',coalesce(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'table_name',receipt_summary.table_name,
          'batch_count',receipt_summary.batch_count,
          'rows_exported',receipt_summary.rows_exported,
          'receipt_sha256',receipt_summary.receipt_sha256
        )
        ORDER BY receipt_summary.table_name
      )
      FROM receipt_summary
    ),
    '[]'::jsonb
  )
);
$function$;


-- PostgREST exposes public RPCs. Keep receipts private and expose only a
-- service-role-only SECURITY DEFINER wrapper for the authenticated Edge Function.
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
  SELECT private.get_shard_data_import_reconciliation(
    p_run_id,
    p_shard_id,
    p_source_project_ref
  );
$function$;

REVOKE ALL ON FUNCTION public.get_shard_data_import_reconciliation(uuid,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_shard_data_import_reconciliation(uuid,text,text)
  TO service_role;

REVOKE ALL ON FUNCTION private.get_shard_data_import_reconciliation(uuid,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.get_shard_data_import_reconciliation(uuid,text,text)
  TO service_role;


RESET lock_timeout;
RESET statement_timeout;
