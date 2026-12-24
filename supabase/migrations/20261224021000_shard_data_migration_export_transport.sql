-- Return the exact PostgreSQL JSONB text for source rows so the
-- runner can verify the source digest before parsing or normalizing values.
CREATE OR REPLACE FUNCTION public.export_shard_data_migration_batch_transport(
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
  v_export jsonb;
  v_rows jsonb;
  v_rows_text text;
  v_digest text;
BEGIN
  v_export := public.export_shard_data_migration_batch(
    p_run_id,p_lease_token,p_shard_id,p_table_name,p_after_cursor,p_limit
  );
  v_rows := v_export->'rows';
  IF jsonb_typeof(v_rows) <> 'array' THEN
    RAISE EXCEPTION 'migration_export_rows_array_required';
  END IF;

  v_rows_text := v_rows::text;
  v_digest := encode(
    extensions.digest(convert_to(v_rows_text,'UTF8'),'sha256'),
    'hex'
  );
  IF v_digest IS DISTINCT FROM v_export->>'payload_sha256' THEN
    RAISE EXCEPTION 'migration_source_export_digest_mismatch';
  END IF;

  RETURN (v_export - 'rows') ||
    jsonb_build_object('rows_json_text',v_rows_text);
END;
$function$;

REVOKE ALL ON FUNCTION public.export_shard_data_migration_batch_transport(uuid,uuid,text,text,text,integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.export_shard_data_migration_batch_transport(uuid,uuid,text,text,text,integer)
  TO service_role;
