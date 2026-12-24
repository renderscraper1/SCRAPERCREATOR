SET lock_timeout = '1500ms';
SET statement_timeout = '30s';

-- Capture only keys and operations. The source row is read at replay time, so
-- the delta ledger stays small even when product evidence JSON is large.
ALTER TABLE public.shard_data_migration_runs
  ADD COLUMN IF NOT EXISTS delta_capture_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS delta_capture_started_at timestamptz;

CREATE TABLE IF NOT EXISTS public.shard_data_migration_deltas (
  delta_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_id uuid NOT NULL REFERENCES public.shard_data_migration_runs(run_id) ON DELETE CASCADE,
  shard_id text,
  table_name text NOT NULL CHECK (table_name = ANY (ARRAY[
    'site_profiles','site_catalog_profiles','site_crawl_jobs',
    'site_categories','site_category_pages','site_crawl_candidates',
    'product_extractions','product_extraction_runs',
    'product_extraction_queue','product_enrichment_queue'
  ])),
  primary_key text NOT NULL,
  operation text NOT NULL CHECK (operation IN ('upsert','delete')),
  canonical_domain text,
  created_at timestamptz NOT NULL DEFAULT now(),
  processed_at timestamptz,
  processed_batch_id uuid
);
CREATE INDEX IF NOT EXISTS shard_data_migration_deltas_pending_idx
  ON public.shard_data_migration_deltas(run_id,shard_id,table_name,delta_id)
  WHERE processed_at IS NULL;
CREATE INDEX IF NOT EXISTS shard_data_migration_deltas_unassigned_idx
  ON public.shard_data_migration_deltas(run_id,delta_id)
  WHERE processed_at IS NULL AND shard_id IS NULL;
ALTER TABLE public.shard_data_migration_deltas ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shard_data_migration_deltas FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.shard_data_migration_deltas TO service_role;

-- Only one coordinator copy may capture writes at a time.
CREATE UNIQUE INDEX IF NOT EXISTS shard_data_migration_one_delta_capture_idx
  ON public.shard_data_migration_runs(source_project_ref)
  WHERE delta_capture_enabled = true;

CREATE OR REPLACE FUNCTION private.enqueue_shard_data_migration_delta(
  p_run_id uuid,
  p_table_name text,
  p_primary_key text,
  p_operation text,
  p_source_domain text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private'
AS $function$
DECLARE
  v_canonical_domain text;
  v_shard_id text;
  v_enabled boolean;
BEGIN
  IF p_primary_key IS NULL OR p_primary_key = '' THEN
    RETURN;
  END IF;

  SELECT r.delta_capture_enabled
  INTO v_enabled
  FROM public.shard_data_migration_runs r
  WHERE r.run_id = p_run_id
    AND r.status IN ('copying','completed');

  IF v_enabled IS DISTINCT FROM true THEN
    RETURN;
  END IF;

  v_canonical_domain :=
    lower(regexp_replace(btrim(coalesce(p_source_domain,'')), '^www[.]', ''));

  SELECT a.shard_id
  INTO v_shard_id
  FROM public.shard_data_migration_domain_assignments a
  WHERE a.run_id = p_run_id
    AND a.canonical_domain = v_canonical_domain
  ORDER BY a.shard_id
  LIMIT 1;

  -- A delete for a domain that was never assigned cannot leave a worker copy
  -- behind. An upsert without an owner is recorded as a blocker for review.
  IF v_shard_id IS NULL AND p_operation = 'delete' THEN
    RETURN;
  END IF;

  INSERT INTO public.shard_data_migration_deltas(
    run_id,shard_id,table_name,primary_key,operation,canonical_domain
  ) VALUES (
    p_run_id,v_shard_id,p_table_name,p_primary_key,p_operation,
    nullif(v_canonical_domain,'')
  );
END;
$function$;

CREATE OR REPLACE FUNCTION private.capture_shard_data_migration_delta()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private'
AS $function$
DECLARE
  v_pk_field text;
  v_old jsonb;
  v_new jsonb;
  v_old_key text;
  v_new_key text;
  v_old_domain text;
  v_new_domain text;
  v_run_id uuid;
BEGIN
  IF TG_TABLE_NAME IN ('site_profiles','site_catalog_profiles','site_crawl_jobs') THEN
    v_pk_field := 'domain';
  ELSE
    v_pk_field := 'id';
  END IF;

  IF TG_OP <> 'INSERT' THEN
    v_old := to_jsonb(OLD);
    v_old_key := v_old ->> v_pk_field;
    IF TG_TABLE_NAME = 'product_extraction_queue' THEN
      v_old_domain := public.product_extraction_queue_domain(v_old ->> 'url');
    ELSE
      v_old_domain := v_old ->> 'domain';
    END IF;
  END IF;

  IF TG_OP <> 'DELETE' THEN
    v_new := to_jsonb(NEW);
    v_new_key := v_new ->> v_pk_field;
    IF TG_TABLE_NAME = 'product_extraction_queue' THEN
      v_new_domain := public.product_extraction_queue_domain(v_new ->> 'url');
    ELSE
      v_new_domain := v_new ->> 'domain';
    END IF;
  END IF;

  FOR v_run_id IN
    SELECT r.run_id
    FROM public.shard_data_migration_runs r
    WHERE r.delta_capture_enabled
      AND r.status IN ('copying','completed')
  LOOP
    -- The final reconciliation/completion path takes the exclusive form of
    -- this lock. A write either becomes visible to its check or is captured
    -- immediately after the check commits.
    PERFORM pg_advisory_xact_lock_shared(
      hashtextextended('scrapercreator:shard-delta:' || v_run_id::text, 0)
    );

    IF TG_OP = 'DELETE' THEN
      PERFORM private.enqueue_shard_data_migration_delta(
        v_run_id,TG_TABLE_NAME,v_old_key,'delete',v_old_domain
      );
    ELSIF TG_OP = 'INSERT' THEN
      PERFORM private.enqueue_shard_data_migration_delta(
        v_run_id,TG_TABLE_NAME,v_new_key,'upsert',v_new_domain
      );
    ELSIF v_old_key IS DISTINCT FROM v_new_key
       OR lower(regexp_replace(btrim(coalesce(v_old_domain,'')), '^www[.]', ''))
          IS DISTINCT FROM
          lower(regexp_replace(btrim(coalesce(v_new_domain,'')), '^www[.]', '')) THEN
      PERFORM private.enqueue_shard_data_migration_delta(
        v_run_id,TG_TABLE_NAME,v_old_key,'delete',v_old_domain
      );
      PERFORM private.enqueue_shard_data_migration_delta(
        v_run_id,TG_TABLE_NAME,v_new_key,'upsert',v_new_domain
      );
    ELSE
      PERFORM private.enqueue_shard_data_migration_delta(
        v_run_id,TG_TABLE_NAME,v_new_key,'upsert',v_new_domain
      );
    END IF;
  END LOOP;

  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.site_profiles;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.site_profiles
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.site_catalog_profiles;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.site_catalog_profiles
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.site_crawl_jobs;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.site_crawl_jobs
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.site_categories;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.site_categories
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.site_category_pages;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.site_category_pages
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.site_crawl_candidates;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.site_crawl_candidates
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.product_extractions;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.product_extractions
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.product_extraction_runs;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.product_extraction_runs
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.product_extraction_queue;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.product_extraction_queue
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

DROP TRIGGER IF EXISTS shard_data_migration_delta_capture ON public.product_enrichment_queue;
CREATE TRIGGER shard_data_migration_delta_capture
AFTER INSERT OR UPDATE OR DELETE ON public.product_enrichment_queue
FOR EACH ROW EXECUTE FUNCTION private.capture_shard_data_migration_delta();

-- Prepare a run and turn on capture before returning its id. SHARE locks wait
-- briefly for in-flight writes and prevent a gap between the baseline and the
-- first captured event. If the lock cannot be obtained quickly, this fails
-- without enabling capture; the caller can safely retry.
CREATE OR REPLACE FUNCTION public.enable_shard_data_migration_delta_capture(p_run_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private'
SET lock_timeout = '1500ms'
SET statement_timeout = '15s'
AS $function$
DECLARE
  v_run public.shard_data_migration_runs%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(
    hashtextextended('scrapercreator:shard-delta:' || p_run_id::text, 0)
  );

  SELECT * INTO v_run
  FROM public.shard_data_migration_runs
  WHERE run_id = p_run_id
  FOR UPDATE;

  IF NOT FOUND OR v_run.status <> 'copying' OR v_run.delta_capture_enabled THEN
    RAISE EXCEPTION 'delta_capture_requires_new_copying_run';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.shard_data_migration_progress p
    WHERE p.run_id = p_run_id
      AND (p.rows_exported <> 0 OR p.batches_completed <> 0 OR p.last_cursor IS NOT NULL OR p.is_complete)
  ) THEN
    RAISE EXCEPTION 'delta_capture_must_start_before_first_copy_batch';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.shard_data_migration_runs r
    WHERE r.run_id <> p_run_id AND r.delta_capture_enabled
  ) THEN
    RAISE EXCEPTION 'another_migration_delta_capture_is_enabled';
  END IF;

  LOCK TABLE
    public.site_profiles,
    public.site_catalog_profiles,
    public.site_crawl_jobs,
    public.site_categories,
    public.site_category_pages,
    public.site_crawl_candidates,
    public.product_extractions,
    public.product_extraction_runs,
    public.product_extraction_queue,
    public.product_enrichment_queue
  IN SHARE MODE;

  UPDATE public.shard_data_migration_runs
  SET delta_capture_enabled = true,
      delta_capture_started_at = now(),
      updated_at = now()
  WHERE run_id = p_run_id;

  RETURN jsonb_build_object(
    'enabled',true,
    'run_id',p_run_id,
    'started_at',(SELECT delta_capture_started_at FROM public.shard_data_migration_runs WHERE run_id=p_run_id)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.prepare_shard_data_migration_with_delta_capture(p_seed integer DEFAULT 131)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private'
AS $function$
DECLARE
  v_prepared jsonb;
  v_run_id uuid;
  v_capture jsonb;
BEGIN
  v_prepared := public.prepare_shard_data_migration(p_seed);
  v_run_id := (v_prepared ->> 'run_id')::uuid;
  v_capture := public.enable_shard_data_migration_delta_capture(v_run_id);
  RETURN v_prepared || jsonb_build_object('delta_capture',v_capture);
END;
$function$;

-- Export a compact batch of changed primary keys. It reads the latest source
-- row at replay time and includes all queued events for the selected keys.
CREATE OR REPLACE FUNCTION public.export_shard_data_migration_delta_batch(
  p_run_id uuid,
  p_lease_token uuid,
  p_shard_id text,
  p_table_name text,
  p_limit integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, extensions'
AS $function$
DECLARE
  v_pk_field text;
  v_domain_expr text;
  v_row_expr text;
  v_membership text;
  v_sql text;
  v_keys text[];
  v_found_keys text[];
  v_event_ids bigint[];
  v_latest_deletes text[];
  v_delete_keys text[];
  v_rows jsonb := '[]'::jsonb;
  v_count integer;
  v_event_count integer;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 250 THEN
    RAISE EXCEPTION 'migration_delta_batch_limit_out_of_range';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.shard_data_migration_runs
    WHERE run_id=p_run_id AND lease_token=p_lease_token
      AND lease_until > now() AND status IN ('copying','completed')
      AND delta_capture_enabled
  ) THEN
    RAISE EXCEPTION 'migration_delta_lease_invalid';
  END IF;

  IF p_table_name NOT IN (
    'site_profiles','site_catalog_profiles','site_crawl_jobs',
    'site_categories','site_category_pages','site_crawl_candidates',
    'product_extractions','product_extraction_runs',
    'product_extraction_queue','product_enrichment_queue'
  ) THEN
    RAISE EXCEPTION 'migration_delta_table_not_allowlisted';
  END IF;

  IF p_table_name IN ('site_profiles','site_catalog_profiles','site_crawl_jobs') THEN
    v_pk_field := 'domain';
    v_domain_expr := 't.domain';
    v_row_expr := 'to_jsonb(t)';
  ELSIF p_table_name = 'product_extraction_queue' THEN
    v_pk_field := 'id';
    v_domain_expr := 'public.product_extraction_queue_domain(t.url)';
    v_row_expr := 'to_jsonb(t)';
  ELSE
    v_pk_field := 'id';
    v_domain_expr := 't.domain';
    v_row_expr := 'to_jsonb(t)';
  END IF;

  IF p_table_name = 'product_extractions' THEN
    v_row_expr := 'to_jsonb(t) || jsonb_build_object(''price'', CASE WHEN t.price IS NULL THEN NULL ELSE to_jsonb(t.price::text) END, ''confidence'', to_jsonb(t.confidence::text), ''global_product_id'',NULL,''identity_candidate_id'',NULL,''identity_status'',''unmatched'',''identity_confidence'',0)';
  END IF;

  SELECT array_agg(k.primary_key ORDER BY k.first_delta_id)
  INTO v_keys
  FROM (
    SELECT d.primary_key,min(d.delta_id) AS first_delta_id
    FROM public.shard_data_migration_deltas d
    WHERE d.run_id=p_run_id AND d.shard_id=p_shard_id
      AND d.table_name=p_table_name AND d.processed_at IS NULL
    GROUP BY d.primary_key
    ORDER BY min(d.delta_id)
    LIMIT p_limit
  ) k;

  IF coalesce(cardinality(v_keys),0)=0 THEN
    RETURN jsonb_build_object(
      'run_id',p_run_id,'shard_id',p_shard_id,'table_name',p_table_name,
      'event_ids','[]'::jsonb,'rows','[]'::jsonb,'delete_keys','[]'::jsonb,
      'event_count',0
    );
  END IF;

  SELECT array_agg(d.delta_id ORDER BY d.delta_id),
         count(*)::integer
  INTO v_event_ids,v_event_count
  FROM public.shard_data_migration_deltas d
  WHERE d.run_id=p_run_id AND d.shard_id=p_shard_id
    AND d.table_name=p_table_name AND d.processed_at IS NULL
    AND d.primary_key = ANY(v_keys);

  SELECT array_agg(x.primary_key)
  INTO v_latest_deletes
  FROM (
    SELECT DISTINCT ON (d.primary_key) d.primary_key,d.operation
    FROM public.shard_data_migration_deltas d
    WHERE d.run_id=p_run_id AND d.shard_id=p_shard_id
      AND d.table_name=p_table_name AND d.processed_at IS NULL
      AND d.primary_key = ANY(v_keys)
    ORDER BY d.primary_key,d.delta_id DESC
  ) x
  WHERE x.operation='delete';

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
    'SELECT COALESCE(jsonb_agg(%1$s ORDER BY t.%2$I), ''[]''::jsonb),
            COALESCE(array_agg(t.%2$I::text), ARRAY[]::text[])
     FROM public.%3$I t
     WHERE t.%2$I::text = ANY($3)
       AND %4$s',
    v_row_expr,v_pk_field,p_table_name,v_membership
  );
  EXECUTE v_sql INTO v_rows,v_found_keys USING p_run_id,p_shard_id,v_keys;

  SELECT coalesce(array_agg(k),ARRAY[]::text[])
  INTO v_delete_keys
  FROM unnest(v_keys) AS selected(k)
  WHERE NOT (k = ANY(coalesce(v_found_keys,ARRAY[]::text[])))
     OR k = ANY(coalesce(v_latest_deletes,ARRAY[]::text[]));

  v_count := cardinality(v_keys);
  RETURN jsonb_build_object(
    'run_id',p_run_id,
    'shard_id',p_shard_id,
    'table_name',p_table_name,
    'event_ids',to_jsonb(v_event_ids),
    'rows',v_rows,
    'delete_keys',to_jsonb(v_delete_keys),
    'event_count',v_count,
    'source_events',v_event_count
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.ack_shard_data_migration_delta_batch(
  p_run_id uuid,
  p_lease_token uuid,
  p_shard_id text,
  p_table_name text,
  p_event_ids bigint[],
  p_batch_id uuid,
  p_payload_sha256 text,
  p_row_count integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public'
AS $function$
DECLARE
  v_expected integer;
  v_updated integer;
BEGIN
  IF p_payload_sha256 !~ '^[0-9a-f]{64}$'
     OR p_batch_id IS NULL
     OR p_row_count IS NULL OR p_row_count < 1 OR p_row_count > 250
     OR coalesce(cardinality(p_event_ids),0) < 1 THEN
    RAISE EXCEPTION 'migration_delta_receipt_invalid';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.shard_data_migration_runs
    WHERE run_id=p_run_id AND lease_token=p_lease_token
      AND lease_until > now() AND status IN ('copying','completed')
      AND delta_capture_enabled
  ) THEN
    RAISE EXCEPTION 'migration_delta_lease_invalid';
  END IF;

  SELECT count(*)::integer INTO v_expected
  FROM public.shard_data_migration_deltas d
  WHERE d.run_id=p_run_id AND d.shard_id=p_shard_id
    AND d.table_name=p_table_name
    AND d.delta_id=ANY(p_event_ids)
    AND d.processed_at IS NULL;

  IF v_expected <> cardinality(p_event_ids) THEN
    RAISE EXCEPTION 'migration_delta_event_set_changed';
  END IF;

  INSERT INTO public.shard_data_migration_batches(
    run_id,shard_id,table_name,batch_id,payload_sha256,row_count
  ) VALUES (
    p_run_id,p_shard_id,p_table_name,p_batch_id,p_payload_sha256,p_row_count
  )
  ON CONFLICT(run_id,shard_id,table_name,batch_id) DO NOTHING;

  UPDATE public.shard_data_migration_deltas
  SET processed_at=now(),processed_batch_id=p_batch_id
  WHERE run_id=p_run_id AND shard_id=p_shard_id AND table_name=p_table_name
    AND delta_id=ANY(p_event_ids) AND processed_at IS NULL;
  GET DIAGNOSTICS v_updated = ROW_COUNT;

  IF v_updated <> cardinality(p_event_ids) THEN
    RAISE EXCEPTION 'migration_delta_ack_count_mismatch';
  END IF;

  UPDATE public.shard_data_migration_progress
  SET rows_exported=rows_exported+p_row_count,
      batches_completed=batches_completed+1,
      updated_at=now()
  WHERE run_id=p_run_id AND shard_id=p_shard_id AND table_name=p_table_name;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'migration_delta_progress_row_missing';
  END IF;

  RETURN jsonb_build_object('acknowledged',v_updated,'batch_id',p_batch_id);
END;
$function$;

-- Allow the same bounded controller to run catch-up batches after the initial
-- copy has been marked complete. New source writes remain captured until cutover.
CREATE OR REPLACE FUNCTION public.claim_shard_data_migration_run(
  p_run_id uuid,
  p_lease_seconds integer DEFAULT 150
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public'
AS $function$
DECLARE v_token uuid;
BEGIN
  UPDATE public.shard_data_migration_runs
  SET lease_token=gen_random_uuid(),
      lease_until=now()+make_interval(secs=>greatest(30,least(coalesce(p_lease_seconds,150),300))),
      updated_at=now()
  WHERE run_id=p_run_id
    AND (status='copying' OR (status='completed' AND delta_capture_enabled))
    AND (lease_until IS NULL OR lease_until < now())
  RETURNING lease_token INTO v_token;
  RETURN v_token;
END;
$function$;

-- The exclusive lock makes the no-pending-delta check a barrier against writers.
CREATE OR REPLACE FUNCTION public.complete_shard_data_migration_run(
  p_run_id uuid,
  p_lease_token uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public'
SET lock_timeout = '2s'
SET statement_timeout = '30s'
AS $function$
BEGIN
  PERFORM pg_advisory_xact_lock(
    hashtextextended('scrapercreator:shard-delta:' || p_run_id::text, 0)
  );

  IF EXISTS (
    SELECT 1 FROM public.shard_data_migration_deltas
    WHERE run_id=p_run_id AND processed_at IS NULL
  ) THEN
    RETURN false;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.shard_data_migration_progress
    WHERE run_id=p_run_id AND NOT is_complete
  ) THEN
    RETURN false;
  END IF;

  UPDATE public.shard_data_migration_runs
  SET status = 'completed',
      completed_at = COALESCE(completed_at,now()),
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

-- Replace the receipt/source barrier to include current worker row counts and
-- to serialize its final check against in-flight delta-producing transactions.
CREATE OR REPLACE FUNCTION public.confirm_shard_data_migration_reconciliation(
  p_run_id uuid,
  p_lease_token uuid,
  p_worker_manifests jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, extensions'
SET lock_timeout = '2s'
SET statement_timeout = '30s'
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
  v_worker_current_rows bigint;
  v_domain_expr text;
  v_normalized_expr text;
  v_sql text;
  v_unassigned_rows bigint;
  v_unknown_queue_rows bigint;
  v_table_name text;
  v_worker_count integer;
  v_worker_unique integer;
  v_receipt_count integer;
BEGIN
  PERFORM pg_advisory_xact_lock(
    hashtextextended('scrapercreator:shard-delta:' || p_run_id::text, 0)
  );

  SELECT *
  INTO v_run
  FROM public.shard_data_migration_runs
  WHERE run_id = p_run_id
    AND lease_token = p_lease_token
    AND lease_until > now()
    AND status IN ('copying','completed')
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('verified',false,'reason','migration_run_lease_invalid');
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.shard_data_migration_deltas
    WHERE run_id=p_run_id AND processed_at IS NULL
  ) THEN
    RETURN jsonb_build_object('verified',false,'reason','migration_delta_events_pending');
  END IF;

  SELECT count(*)::bigint
  INTO v_unknown_queue_rows
  FROM public.product_extraction_queue q
  WHERE public.product_extraction_queue_domain(q.url) = 'unknown';

  IF v_unknown_queue_rows IS DISTINCT FROM v_run.unknown_queue_rows THEN
    RETURN jsonb_build_object(
      'verified',false,'reason','unknown_queue_rows_changed',
      'prepared_unknown_queue_rows',v_run.unknown_queue_rows,
      'current_unknown_queue_rows',v_unknown_queue_rows
    );
  END IF;

  IF jsonb_typeof(p_worker_manifests) IS DISTINCT FROM 'array' THEN
    RETURN jsonb_build_object('verified',false,'reason','worker_manifests_array_required');
  END IF;

  SELECT count(*), count(DISTINCT value->>'shard_id')
  INTO v_worker_count, v_worker_unique
  FROM jsonb_array_elements(p_worker_manifests);

  IF v_worker_count <> (SELECT count(*) FROM public.shard_data_migration_targets WHERE enabled=true)
     OR v_worker_unique <> v_worker_count THEN
    RETURN jsonb_build_object(
      'verified',false,'reason','worker_manifest_count_mismatch',
      'expected',(SELECT count(*) FROM public.shard_data_migration_targets WHERE enabled=true),
      'received',v_worker_count,'unique_shards',v_worker_unique
    );
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.shard_data_migration_progress p
    WHERE p.run_id=p_run_id AND NOT p.is_complete
  ) THEN
    RETURN jsonb_build_object('verified',false,'reason','copy_progress_incomplete');
  END IF;

  IF (SELECT count(*) FROM public.shard_data_migration_progress WHERE run_id=p_run_id)
     <> (SELECT count(*) FROM public.shard_data_migration_targets WHERE enabled=true) * 10 THEN
    RETURN jsonb_build_object('verified',false,'reason','copy_progress_task_count_mismatch');
  END IF;

  FOR v_worker IN SELECT value FROM jsonb_array_elements(p_worker_manifests)
  LOOP
    SELECT t.project_ref INTO v_target_ref
    FROM public.shard_data_migration_targets t
    WHERE t.shard_id=v_worker->>'shard_id' AND t.enabled=true;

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

    SELECT count(DISTINCT value->>'table_name') INTO v_receipt_count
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
        'verified',false,'reason','worker_current_row_counts_missing',
        'shard_id',v_worker->>'shard_id'
      );
    END IF;
  END LOOP;

  FOR v_progress IN
    SELECT p.* FROM public.shard_data_migration_progress p
    WHERE p.run_id=p_run_id ORDER BY p.shard_id,p.table_order
  LOOP
    SELECT value INTO v_worker
    FROM jsonb_array_elements(p_worker_manifests)
    WHERE value->>'shard_id'=v_progress.shard_id;

    SELECT value INTO v_receipt
    FROM jsonb_array_elements(v_worker->'receipts')
    WHERE value->>'table_name'=v_progress.table_name;

    IF v_receipt IS NULL THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_receipt_missing',
        'shard_id',v_progress.shard_id,'table_name',v_progress.table_name
      );
    END IF;

    SELECT count(*)::bigint,
           coalesce(sum(b.row_count),0)::bigint,
           encode(extensions.digest(convert_to(coalesce(
             string_agg(b.batch_id::text || ':' || b.payload_sha256 || ':' || b.row_count::text,
                        E'\n' ORDER BY b.batch_id),''),'UTF8'),'sha256'),'hex')
    INTO v_source_batches,v_source_rows,v_source_hash
    FROM public.shard_data_migration_batches b
    WHERE b.run_id=p_run_id AND b.shard_id=v_progress.shard_id
      AND b.table_name=v_progress.table_name;

    IF v_source_batches <> v_progress.batches_completed
       OR v_source_rows <> v_progress.rows_exported
       OR (v_receipt->>'batch_count')::bigint IS DISTINCT FROM v_source_batches
       OR (v_receipt->>'rows_exported')::bigint IS DISTINCT FROM v_source_rows
       OR v_receipt->>'receipt_sha256' IS DISTINCT FROM v_source_hash THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_receipt_digest_mismatch',
        'shard_id',v_progress.shard_id,'table_name',v_progress.table_name,
        'coordinator_batches',v_source_batches,'worker_batches',v_receipt->>'batch_count',
        'coordinator_rows',v_source_rows,'worker_rows',v_receipt->>'rows_exported'
      );
    END IF;

    SELECT (value->>'row_count')::bigint INTO v_worker_current_rows
    FROM jsonb_array_elements(v_worker->'current_rows')
    WHERE value->>'table_name'=v_progress.table_name;

    IF v_progress.table_name='product_extraction_queue' THEN
      v_domain_expr := 'public.product_extraction_queue_domain(t.url)';
    ELSE
      v_domain_expr := 't.domain';
    END IF;
    v_normalized_expr :=
      'lower(regexp_replace(btrim((' || v_domain_expr || ')::text), ''^www[.]'', ''''))';

    v_sql := format(
      'SELECT count(*) FROM public.%1$I t
       WHERE nullif(btrim((%2$s)::text), '''') IS NOT NULL
         AND %3$s <> ''unknown''
         AND EXISTS (
           SELECT 1 FROM public.shard_data_migration_domain_assignments a
           WHERE a.run_id=$1 AND a.shard_id=$2 AND a.canonical_domain=%3$s
         )',
      v_progress.table_name,v_domain_expr,v_normalized_expr
    );
    EXECUTE v_sql INTO v_current_rows USING p_run_id,v_progress.shard_id;

    IF v_worker_current_rows IS NULL OR v_worker_current_rows <> v_current_rows THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','worker_source_row_count_mismatch',
        'shard_id',v_progress.shard_id,'table_name',v_progress.table_name,
        'source_rows',v_current_rows,'worker_rows',v_worker_current_rows
      );
    END IF;
  END LOOP;

  FOREACH v_table_name IN ARRAY ARRAY[
    'site_profiles','site_catalog_profiles','site_crawl_jobs',
    'site_categories','site_category_pages','site_crawl_candidates',
    'product_extractions','product_extraction_runs',
    'product_extraction_queue','product_enrichment_queue'
  ]
  LOOP
    IF v_table_name='product_extraction_queue' THEN
      v_domain_expr := 'public.product_extraction_queue_domain(t.url)';
    ELSE
      v_domain_expr := 't.domain';
    END IF;
    v_normalized_expr :=
      'lower(regexp_replace(btrim((' || v_domain_expr || ')::text), ''^www[.]'', ''''))';

    v_sql := format(
      'SELECT count(*) FROM public.%1$I t
       WHERE nullif(btrim((%2$s)::text), '''') IS NOT NULL
         AND %3$s <> ''unknown''
         AND NOT EXISTS (
           SELECT 1 FROM public.shard_data_migration_domain_assignments a
           WHERE a.run_id=$1 AND a.canonical_domain=%3$s
         )',
      v_table_name,v_domain_expr,v_normalized_expr
    );
    EXECUTE v_sql INTO v_unassigned_rows USING p_run_id;
    IF v_unassigned_rows > 0 THEN
      RETURN jsonb_build_object(
        'verified',false,'reason','unassigned_source_domains_detected',
        'table_name',v_table_name,'rows',v_unassigned_rows
      );
    END IF;
  END LOOP;

  UPDATE public.shard_data_migration_runs
  SET reconciliation_required=false,
      reconciliation_verified_at=now(),
      reconciliation_manifest=p_worker_manifests,
      updated_at=now()
  WHERE run_id=p_run_id AND lease_token=p_lease_token;

  RETURN jsonb_build_object(
    'verified',true,'run_id',p_run_id,'verified_at',now(),
    'shards',v_worker_count,
    'tasks',(SELECT count(*) FROM public.shard_data_migration_progress WHERE run_id=p_run_id)
  );
END;
$function$;

REVOKE ALL ON FUNCTION private.enqueue_shard_data_migration_delta(uuid,text,text,text,text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.capture_shard_data_migration_delta()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.enable_shard_data_migration_delta_capture(uuid)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.prepare_shard_data_migration_with_delta_capture(integer)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.export_shard_data_migration_delta_batch(uuid,uuid,text,text,integer)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ack_shard_data_migration_delta_batch(uuid,uuid,text,text,bigint[],uuid,text,integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.enable_shard_data_migration_delta_capture(uuid)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.prepare_shard_data_migration_with_delta_capture(integer)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.export_shard_data_migration_delta_batch(uuid,uuid,text,text,integer)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.ack_shard_data_migration_delta_batch(uuid,uuid,text,text,bigint[],uuid,text,integer)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
