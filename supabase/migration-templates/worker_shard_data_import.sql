-- Worker-side, authenticated and idempotent batch import for SCRAPERCREATOR.
-- No production rows are deleted; every source remains authoritative until a later cutover.
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE SCHEMA IF NOT EXISTS private;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

CREATE TABLE IF NOT EXISTS private.shard_data_import_tokens (
  shard_id text NOT NULL,
  token_hash text NOT NULL CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  last_used_at timestamptz,
  PRIMARY KEY (shard_id, token_hash)
);
ALTER TABLE private.shard_data_import_tokens ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.shard_data_import_tokens FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.shard_data_import_tokens TO service_role;

CREATE TABLE IF NOT EXISTS private.shard_data_import_receipts (
  run_id uuid NOT NULL,
  shard_id text NOT NULL,
  source_project_ref text NOT NULL,
  table_name text NOT NULL,
  batch_id uuid NOT NULL,
  payload_sha256 text NOT NULL CHECK (payload_sha256 ~ '^[0-9a-f]{64}$'),
  row_count integer NOT NULL CHECK (row_count >= 0),
  rows_affected integer NOT NULL DEFAULT 0 CHECK (rows_affected >= 0),
  imported_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (run_id, shard_id, table_name, batch_id)
);
CREATE INDEX IF NOT EXISTS shard_data_import_receipts_imported_idx
  ON private.shard_data_import_receipts(imported_at DESC);
ALTER TABLE private.shard_data_import_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.shard_data_import_receipts FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON private.shard_data_import_receipts TO service_role;

CREATE OR REPLACE FUNCTION public.verify_shard_data_import_token(p_shard_id text, p_token text)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT COALESCE(
    p_shard_id IS NOT NULL AND p_token IS NOT NULL AND p_token <> ''
    AND EXISTS (
      SELECT 1
      FROM private.shard_data_import_tokens t
      WHERE t.shard_id = p_shard_id
        AND t.is_active
        AND t.token_hash = encode(extensions.digest(convert_to(p_token,'UTF8'),'sha256'),'hex')
    ),
    false
  );
$function$;

-- A worker stores the product snapshot locally, but global identity remains central.
-- This trigger deliberately never creates per-shard global_products or identity candidates.
CREATE OR REPLACE FUNCTION public.sync_product_global_identity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = 'public'
AS $function$
BEGIN
  NEW.global_product_id := NULL;
  NEW.identity_candidate_id := NULL;
  NEW.identity_status := 'unmatched';
  NEW.identity_confidence := 0;
  RETURN NEW;
END;
$function$;

-- Preserve source values exactly while importing a snapshot. Normal extraction writes
-- still use the production price-observation rules after the import transaction ends.
CREATE OR REPLACE FUNCTION public.maintain_product_price_observation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = 'public'
AS $function$
DECLARE
  requested_status text;
BEGIN
  IF current_setting('app.shard_data_import', true) = 'on' THEN
    RETURN NEW;
  END IF;

  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    requested_status := 'observed';
  ELSIF NEW.price_observation_status IN ('quote_required','out_of_stock','price_unpublished') THEN
    requested_status := NEW.price_observation_status;
  ELSIF NEW.price IS NOT NULL THEN
    requested_status := 'nonpositive';
  ELSE
    requested_status := 'missing';
  END IF;

  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    NEW.price_observation_status := 'observed';
    NEW.price_observed_at := COALESCE(NEW.price_observed_at, NEW.fetched_at, now());
  ELSE
    NEW.price_observation_status := requested_status;
    IF TG_OP = 'UPDATE' AND OLD.price IS NOT NULL AND OLD.price > 0 THEN
      NEW.price := OLD.price;
      NEW.currency := OLD.currency;
      NEW.price_observed_at := OLD.price_observed_at;
    ELSE
      NEW.price_observed_at := NULL;
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.apply_shard_data_import_batch(
  p_run_id uuid,
  p_shard_id text,
  p_source_project_ref text,
  p_table_name text,
  p_batch_id uuid,
  p_rows jsonb,
  p_payload_sha256 text,
  p_row_count integer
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
  v_conflict_action text;
  v_identity_override text := '';
  v_rows_affected integer := 0;
  v_digest text;
  v_allowed boolean := false;
  v_current_shard text;
  v_runtime_cap integer;
  v_active_count bigint;
BEGIN
  IF p_run_id IS NULL OR p_batch_id IS NULL OR p_shard_id IS NULL
     OR p_source_project_ref !~ '^[a-z0-9]{20}$'
     OR p_payload_sha256 !~ '^[0-9a-f]{64}$'
     OR p_row_count IS NULL OR p_row_count < 1
     OR jsonb_typeof(p_rows) <> 'array'
     OR jsonb_array_length(p_rows) <> p_row_count THEN
    RAISE EXCEPTION 'invalid_import_batch_metadata';
  END IF;

  -- The import Edge Function verifies SHA-256 over the exact JSON transport bytes
  -- before calling this service-role-only RPC. Do not hash jsonb::text here:
  -- JSON serialization may normalize numeric scale between PostgreSQL and JS.
  v_digest := p_payload_sha256;

  SELECT shard_id INTO v_current_shard
  FROM private.scraper_worker_runtime
  WHERE singleton
  FOR UPDATE;

  IF v_current_shard IS NOT NULL AND v_current_shard <> p_shard_id THEN
    RAISE EXCEPTION 'worker_shard_identity_mismatch';
  END IF;
  UPDATE private.scraper_worker_runtime
  SET shard_id = p_shard_id, updated_at = now()
  WHERE singleton AND shard_id IS NULL;

  SELECT * INTO v_existing
  FROM private.shard_data_import_receipts
  WHERE run_id = p_run_id AND shard_id = p_shard_id
    AND table_name = p_table_name AND batch_id = p_batch_id;
  IF FOUND THEN
    IF v_existing.payload_sha256 <> p_payload_sha256 OR
       v_existing.row_count <> p_row_count OR
       v_existing.source_project_ref <> p_source_project_ref THEN
      RAISE EXCEPTION 'import_batch_id_reused_with_different_payload';
    END IF;
    RETURN jsonb_build_object(
      'applied', true, 'already_applied', true,
      'batch_id', p_batch_id, 'table_name', p_table_name,
      'row_count', v_existing.row_count, 'rows_affected', v_existing.rows_affected,
      'payload_sha256', v_existing.payload_sha256
    );
  END IF;

  v_allowed := p_table_name = ANY (ARRAY[
    'site_profiles','site_catalog_profiles','site_crawl_jobs',
    'site_categories','site_crawl_candidates','site_category_pages',
    'product_extractions','product_extraction_runs',
    'product_extraction_queue','product_enrichment_queue'
  ]);
  IF NOT v_allowed THEN
    RAISE EXCEPTION 'import_table_not_allowlisted';
  END IF;

  SELECT
    string_agg(format('%I', a.attname), ', ' ORDER BY a.attnum),
    string_agg(format('%1$I = EXCLUDED.%1$I', a.attname), ', ' ORDER BY a.attnum)
      FILTER (
        WHERE NOT a.attisdropped
          AND a.attgenerated = ''
          AND a.attidentity = ''
          AND NOT EXISTS (
            SELECT 1
            FROM pg_index pk_index
            CROSS JOIN LATERAL unnest(pk_index.indkey) AS pk_key(attnum)
            WHERE pk_index.indrelid = a.attrelid
              AND pk_index.indisprimary
              AND pk_key.attnum = a.attnum
          )
      ),
    (
      SELECT string_agg(format('%I', pa.attname), ', ' ORDER BY key_col.ordinality)
      FROM pg_index pi
      CROSS JOIN LATERAL unnest(pi.indkey) WITH ORDINALITY AS key_col(attnum, ordinality)
      JOIN pg_attribute pa
        ON pa.attrelid = pi.indrelid AND pa.attnum = key_col.attnum
      WHERE pi.indrelid = a.attrelid AND pi.indisprimary
    )
  INTO v_columns, v_updates, v_pk_columns
  FROM pg_attribute a
  WHERE a.attrelid = format('public.%I', p_table_name)::regclass
    AND a.attnum > 0 AND NOT a.attisdropped
    AND a.attgenerated = ''
  GROUP BY a.attrelid;

  IF v_columns IS NULL OR v_pk_columns IS NULL THEN
    RAISE EXCEPTION 'import_table_schema_or_primary_key_missing';
  END IF;

  -- Primary keys and identity columns are immutable during conflict updates.
  -- This still preserves source IDs on INSERT (with OVERRIDING SYSTEM VALUE),
  -- while making replays/upserts legal for GENERATED ALWAYS identity columns.
  v_conflict_action := CASE
    WHEN v_updates IS NULL THEN ' DO NOTHING'
    ELSE format(' DO UPDATE SET %s', v_updates)
  END;

  PERFORM set_config('app.shard_data_import','on',true);

  IF p_table_name = 'product_extraction_runs' THEN
    v_identity_override := ' OVERRIDING SYSTEM VALUE';
  END IF;

  EXECUTE format(
    'INSERT INTO public.%1$I (%2$s)%3$s
     SELECT (jsonb_populate_recordset(NULL::public.%1$I, $1)).*
     ON CONFLICT (%5$s)%4$s',
    p_table_name, v_columns, v_identity_override, v_conflict_action, v_pk_columns
  )
  USING p_rows;

  GET DIAGNOSTICS v_rows_affected = ROW_COUNT;

  INSERT INTO private.shard_data_import_receipts(
    run_id,shard_id,source_project_ref,table_name,batch_id,
    payload_sha256,row_count,rows_affected
  ) VALUES (
    p_run_id,p_shard_id,p_source_project_ref,p_table_name,p_batch_id,
    p_payload_sha256,p_row_count,v_rows_affected
  );

  RETURN jsonb_build_object(
    'applied', true, 'already_applied', false,
    'batch_id', p_batch_id, 'table_name', p_table_name,
    'row_count', p_row_count, 'rows_affected', v_rows_affected,
    'payload_sha256', p_payload_sha256
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.finish_shard_data_import(p_shard_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private'
AS $function$
DECLARE
  v_runtime private.scraper_worker_runtime%ROWTYPE;
  v_active_extractions bigint;
  v_active_categories bigint;
  v_sequence text;
  v_max_id bigint;
BEGIN
  SELECT * INTO v_runtime
  FROM private.scraper_worker_runtime WHERE singleton FOR UPDATE;
  IF NOT FOUND OR v_runtime.shard_id <> p_shard_id THEN
    RAISE EXCEPTION 'worker_shard_identity_mismatch';
  END IF;

  -- Reconcile the exact queue count under the same singleton-row lock used
  -- by the queue trigger. This is a normal SQL update, not a direct trigger call.
  PERFORM 1
  FROM private.product_extraction_queue_backlog_state
  WHERE singleton
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction queue backlog state row is missing';
  END IF;

  SELECT count(*) INTO v_active_extractions
  FROM public.product_extraction_queue
  WHERE status IN ('pending','processing');

  UPDATE private.product_extraction_queue_backlog_state
  SET active_count = v_active_extractions,
      initialized = true,
      initialized_at = coalesce(initialized_at, clock_timestamp()),
      updated_at = clock_timestamp()
  WHERE singleton;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction queue backlog state row is missing';
  END IF;
  SELECT count(*) INTO v_active_categories
  FROM public.site_category_pages
  WHERE status IN ('pending','processing');

  IF v_active_extractions > v_runtime.max_active_extraction_jobs THEN
    RAISE EXCEPTION 'worker_extraction_backlog_exceeds_capacity: % > %',
      v_active_extractions,v_runtime.max_active_extraction_jobs;
  END IF;
  IF v_active_categories > v_runtime.max_active_category_pages THEN
    RAISE EXCEPTION 'worker_category_backlog_exceeds_capacity: % > %',
      v_active_categories,v_runtime.max_active_category_pages;
  END IF;

  v_sequence := pg_get_serial_sequence('public.product_extraction_runs','id');
  IF v_sequence IS NOT NULL THEN
    SELECT max(id) INTO v_max_id FROM public.product_extraction_runs;
    IF v_max_id IS NULL THEN
      PERFORM setval(v_sequence,1,false);
    ELSE
      PERFORM setval(v_sequence,v_max_id,true);
    END IF;
  END IF;

  UPDATE private.scraper_worker_runtime
  SET status='standby', updated_at=now()
  WHERE singleton;

  RETURN jsonb_build_object(
    'shard_id',p_shard_id,
    'runtime_status','standby',
    'active_extraction_jobs',v_active_extractions,
    'active_category_pages',v_active_categories,
    'products',(SELECT count(*) FROM public.product_extractions),
    'runs',(SELECT count(*) FROM public.product_extraction_runs),
    'categories',(SELECT count(*) FROM public.site_categories),
    'category_pages',(SELECT count(*) FROM public.site_category_pages),
    'candidates',(SELECT count(*) FROM public.site_crawl_candidates),
    'extraction_queue',(SELECT count(*) FROM public.product_extraction_queue),
    'enrichment_queue',(SELECT count(*) FROM public.product_enrichment_queue),
    'global_product_links',(SELECT count(*) FROM public.product_extractions WHERE global_product_id IS NOT NULL),
    'identity_candidate_links',(SELECT count(*) FROM public.product_extractions WHERE identity_candidate_id IS NOT NULL),
    'database_bytes',pg_database_size(current_database())
  );
END;
$function$;

ALTER TABLE private.shard_data_import_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.shard_data_import_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON FUNCTION public.verify_shard_data_import_token(text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.apply_shard_data_import_batch(uuid,text,text,text,uuid,jsonb,text,integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.finish_shard_data_import(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_shard_data_import_token(text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.apply_shard_data_import_batch(uuid,text,text,text,uuid,jsonb,text,integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.finish_shard_data_import(text) TO service_role;

ALTER TABLE private.scraper_worker_runtime
  DROP CONSTRAINT IF EXISTS scraper_worker_runtime_max_active_category_pages_check;
ALTER TABLE private.scraper_worker_runtime
  ADD CONSTRAINT scraper_worker_runtime_max_active_category_pages_check
  CHECK (max_active_category_pages BETWEEN 1 AND 12000);

UPDATE private.scraper_worker_runtime
SET max_active_extraction_jobs = 3500,
    max_active_category_pages = 12000,
    updated_at = now()
WHERE singleton;
