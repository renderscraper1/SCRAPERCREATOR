-- Every shard import must expose one deterministic receipt summary for each
-- of the ten allowlisted tables, including tables with no rows.
DO $receipt_manifest$
DECLARE
  v_manifest jsonb;
  v_receipts jsonb;
BEGIN
  v_manifest := private.get_shard_data_import_reconciliation(
    gen_random_uuid(),
    'worker-reconciliation-test',
    'dqbutacrhqqdlvcaheuh'
  );
  v_receipts := v_manifest->'receipts';

  IF jsonb_typeof(v_receipts) IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_receipts) <> 10 THEN
    RAISE EXCEPTION 'worker reconciliation must return exactly ten table receipts: %',v_manifest;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(v_receipts) r
    WHERE (r->>'batch_count')::bigint <> 0
       OR (r->>'rows_exported')::bigint <> 0
       OR r->>'receipt_sha256' IS NULL
  ) THEN
    RAISE EXCEPTION 'empty worker receipt summaries must be deterministic: %',v_manifest;
  END IF;

  IF (v_manifest->>'shard_id') IS DISTINCT FROM 'worker-reconciliation-test'
     OR (v_manifest->>'source_project_ref') IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh' THEN
    RAISE EXCEPTION 'worker receipt manifest identity mismatch';
  END IF;
END;
$receipt_manifest$;

SELECT 'worker shard receipt manifest regression passed' AS result;
