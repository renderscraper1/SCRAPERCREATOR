-- Coordinator-side, resumable copy-only migration to the four worker shards.
-- The coordinator remains authoritative. No source rows or queues are deleted.
CREATE SCHEMA IF NOT EXISTS private;
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

CREATE TABLE IF NOT EXISTS public.shard_data_migration_targets (
  shard_id text PRIMARY KEY CHECK (shard_id ~ '^[a-z][a-z0-9_-]{1,47}$'),
  project_ref text NOT NULL UNIQUE CHECK (project_ref ~ '^[a-z0-9]{20}$'),
  project_url text NOT NULL CHECK (project_url = 'https://' || project_ref || '.supabase.co'),
  bucket_index integer NOT NULL UNIQUE CHECK (bucket_index BETWEEN 0 AND 3),
  import_token_secret_name text NOT NULL UNIQUE,
  enabled boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.shard_data_migration_targets ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shard_data_migration_targets FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.shard_data_migration_targets TO service_role;

CREATE TABLE IF NOT EXISTS public.shard_data_migration_runs (
  run_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  status text NOT NULL DEFAULT 'prepared'
    CHECK (status IN ('prepared','copying','completed','failed','cancelled')),
  source_project_ref text NOT NULL,
  assignment_seed integer NOT NULL,
  copy_started_at timestamptz NOT NULL DEFAULT now(),
  reconciliation_required boolean NOT NULL DEFAULT true,
  source_domain_count integer NOT NULL DEFAULT 0,
  unknown_queue_rows bigint NOT NULL DEFAULT 0,
  lease_token uuid,
  lease_until timestamptz,
  last_error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  started_at timestamptz,
  completed_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.shard_data_migration_runs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shard_data_migration_runs FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.shard_data_migration_runs TO service_role;

CREATE TABLE IF NOT EXISTS public.shard_data_migration_domain_assignments (
  run_id uuid NOT NULL REFERENCES public.shard_data_migration_runs(run_id) ON DELETE CASCADE,
  source_domain text NOT NULL,
  canonical_domain text NOT NULL,
  shard_id text NOT NULL REFERENCES public.shard_data_migration_targets(shard_id),
  bucket_index integer NOT NULL,
  active_extraction_jobs integer NOT NULL DEFAULT 0,
  active_category_pages integer NOT NULL DEFAULT 0,
  crawl_candidates bigint NOT NULL DEFAULT 0,
  product_rows bigint NOT NULL DEFAULT 0,
  extraction_runs bigint NOT NULL DEFAULT 0,
  enrichment_jobs bigint NOT NULL DEFAULT 0,
  PRIMARY KEY (run_id, source_domain)
);
CREATE INDEX IF NOT EXISTS shard_data_migration_domain_bucket_idx
  ON public.shard_data_migration_domain_assignments(run_id,shard_id,canonical_domain);
ALTER TABLE public.shard_data_migration_domain_assignments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shard_data_migration_domain_assignments FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.shard_data_migration_domain_assignments TO service_role;

CREATE TABLE IF NOT EXISTS public.shard_data_migration_progress (
  run_id uuid NOT NULL REFERENCES public.shard_data_migration_runs(run_id) ON DELETE CASCADE,
  shard_id text NOT NULL REFERENCES public.shard_data_migration_targets(shard_id),
  bucket_index integer NOT NULL,
  table_name text NOT NULL CHECK (table_name = ANY (ARRAY[
    'site_profiles','site_catalog_profiles','site_crawl_jobs',
    'site_categories','site_category_pages','site_crawl_candidates',
    'product_extractions','product_extraction_runs',
    'product_extraction_queue','product_enrichment_queue'
  ])),
  table_order integer NOT NULL,
  last_cursor text,
  rows_exported bigint NOT NULL DEFAULT 0,
  batches_completed bigint NOT NULL DEFAULT 0,
  is_complete boolean NOT NULL DEFAULT false,
  last_error text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (run_id,shard_id,table_name)
);
CREATE INDEX IF NOT EXISTS shard_data_migration_progress_ready_idx
  ON public.shard_data_migration_progress(run_id,is_complete,bucket_index,table_order);
ALTER TABLE public.shard_data_migration_progress ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shard_data_migration_progress FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.shard_data_migration_progress TO service_role;

CREATE TABLE IF NOT EXISTS public.shard_data_migration_batches (
  run_id uuid NOT NULL,
  shard_id text NOT NULL,
  table_name text NOT NULL,
  batch_id uuid NOT NULL,
  payload_sha256 text NOT NULL CHECK (payload_sha256 ~ '^[0-9a-f]{64}$'),
  row_count integer NOT NULL CHECK (row_count > 0),
  imported_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (run_id,shard_id,table_name,batch_id)
);
CREATE INDEX IF NOT EXISTS shard_data_migration_batches_imported_idx
  ON public.shard_data_migration_batches(imported_at DESC);
ALTER TABLE public.shard_data_migration_batches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shard_data_migration_batches FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON public.shard_data_migration_batches TO service_role;

CREATE TABLE IF NOT EXISTS private.shard_data_migration_admin_tokens (
  token_hash text PRIMARY KEY CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  token_name text NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  last_used_at timestamptz
);
ALTER TABLE private.shard_data_migration_admin_tokens ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.shard_data_migration_admin_tokens FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.shard_data_migration_admin_tokens TO service_role;

CREATE OR REPLACE FUNCTION public.verify_shard_data_migration_admin_token(p_token text)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT COALESCE(
    p_token IS NOT NULL AND p_token <> ''
    AND EXISTS (
      SELECT 1 FROM private.shard_data_migration_admin_tokens t
      WHERE t.is_active
        AND t.token_hash = encode(extensions.digest(convert_to(p_token,'UTF8'),'sha256'),'hex')
    ),
    false
  );
$function$;

CREATE OR REPLACE FUNCTION public.get_shard_data_import_token(p_shard_id text)
RETURNS text
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT s.decrypted_secret
  FROM public.shard_data_migration_targets t
  JOIN vault.decrypted_secrets s ON s.name = t.import_token_secret_name
  WHERE t.shard_id = p_shard_id
    AND t.enabled;
$function$;

CREATE OR REPLACE FUNCTION public.prepare_shard_data_migration(p_seed integer DEFAULT 131)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, private'
AS $function$
DECLARE
  v_run_id uuid;
  v_domains integer;
  v_unknown bigint;
  v_bad_bucket record;
  v_progress integer;
BEGIN
  IF p_seed IS NULL OR p_seed < 1 OR p_seed > 2147483647 THEN
    RAISE EXCEPTION 'invalid_assignment_seed';
  END IF;
  IF EXISTS (SELECT 1 FROM public.shard_data_migration_runs WHERE status='copying') THEN
    RAISE EXCEPTION 'another_shard_data_migration_is_already_copying';
  END IF;
  IF (SELECT count(*) FROM public.shard_data_migration_targets WHERE enabled) <> 4
     OR (SELECT count(DISTINCT bucket_index) FROM public.shard_data_migration_targets WHERE enabled) <> 4 THEN
    RAISE EXCEPTION 'exactly_four_enabled_worker_targets_with_unique_buckets_required';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.shard_data_migration_targets t
    WHERE t.enabled AND (t.import_token_secret_name IS NULL OR t.import_token_secret_name = '')
  ) THEN
    RAISE EXCEPTION 'worker_import_token_secret_name_missing';
  END IF;

  INSERT INTO public.shard_data_migration_runs(
    status,source_project_ref,assignment_seed,copy_started_at,reconciliation_required
  ) VALUES ('prepared','dqbutacrhqqdlvcaheuh',p_seed,now(),true)
  RETURNING run_id INTO v_run_id;

  WITH raw_domains AS (
    SELECT domain AS source_domain FROM public.site_profiles
    UNION SELECT domain FROM public.site_catalog_profiles
    UNION SELECT domain FROM public.site_crawl_jobs
    UNION SELECT domain FROM public.site_categories
    UNION SELECT domain FROM public.site_category_pages
    UNION SELECT domain FROM public.site_crawl_candidates
    UNION SELECT domain FROM public.product_extractions
    UNION SELECT domain FROM public.product_extraction_runs
    UNION SELECT domain FROM public.product_enrichment_queue
    UNION SELECT public.product_extraction_queue_domain(url) FROM public.product_extraction_queue
  ),
  normalized AS (
    SELECT DISTINCT source_domain,
      lower(regexp_replace(trim(source_domain),'^www[.]','')) AS canonical_domain
    FROM raw_domains
    WHERE source_domain IS NOT NULL AND trim(source_domain) <> ''
  ),
  metrics AS (
    SELECT canonical_domain,
      sum(active_q)::integer AS active_extraction_jobs,
      sum(active_cat)::integer AS active_category_pages,
      sum(candidates)::bigint AS crawl_candidates,
      sum(products)::bigint AS product_rows,
      sum(runs)::bigint AS extraction_runs,
      sum(enrichment)::bigint AS enrichment_jobs
    FROM (
      SELECT public.product_extraction_queue_domain(url) AS canonical_domain,
        count(*) FILTER (WHERE status IN ('pending','processing'))::bigint AS active_q,
        0::bigint AS active_cat,0::bigint AS candidates,0::bigint AS products,0::bigint AS runs,0::bigint AS enrichment
      FROM public.product_extraction_queue
      GROUP BY 1
      UNION ALL
      SELECT lower(regexp_replace(trim(domain),'^www[.]','')),
        0,count(*) FILTER (WHERE status IN ('pending','processing'))::bigint,0,0,0,0
      FROM public.site_category_pages GROUP BY 1
      UNION ALL
      SELECT lower(regexp_replace(trim(domain),'^www[.]','')),0,0,count(*)::bigint,0,0,0
      FROM public.site_crawl_candidates GROUP BY 1
      UNION ALL
      SELECT lower(regexp_replace(trim(domain),'^www[.]','')),0,0,0,count(*)::bigint,0,0
      FROM public.product_extractions GROUP BY 1
      UNION ALL
      SELECT lower(regexp_replace(trim(domain),'^www[.]','')),0,0,0,0,count(*)::bigint,0
      FROM public.product_extraction_runs GROUP BY 1
      UNION ALL
      SELECT lower(regexp_replace(trim(domain),'^www[.]','')),0,0,0,0,0,count(*)::bigint
      FROM public.product_enrichment_queue GROUP BY 1
      UNION ALL
      SELECT lower(regexp_replace(trim(domain),'^www[.]','')),0,0,0,0,0,0
      FROM public.site_profiles GROUP BY 1
      UNION ALL
      SELECT lower(regexp_replace(trim(domain),'^www[.]','')),0,0,0,0,0,0
      FROM public.site_catalog_profiles GROUP BY 1
      UNION ALL
      SELECT lower(regexp_replace(trim(domain),'^www[.]','')),0,0,0,0,0,0
      FROM public.site_crawl_jobs GROUP BY 1
      UNION ALL
      SELECT lower(regexp_replace(trim(domain),'^www[.]','')),0,0,0,0,0,0
      FROM public.site_categories GROUP BY 1
    ) x
    GROUP BY canonical_domain
  )
  INSERT INTO public.shard_data_migration_domain_assignments(
    run_id,source_domain,canonical_domain,shard_id,bucket_index,
    active_extraction_jobs,active_category_pages,crawl_candidates,
    product_rows,extraction_runs,enrichment_jobs
  )
  SELECT v_run_id,n.source_domain,n.canonical_domain,t.shard_id,t.bucket_index,
    coalesce(m.active_extraction_jobs,0),coalesce(m.active_category_pages,0),
    coalesce(m.crawl_candidates,0),coalesce(m.product_rows,0),
    coalesce(m.extraction_runs,0),coalesce(m.enrichment_jobs,0)
  FROM normalized n
  JOIN public.shard_data_migration_targets t
    ON t.enabled AND t.bucket_index = mod(abs(hashtextextended(n.canonical_domain,p_seed)),4)
  LEFT JOIN metrics m ON m.canonical_domain=n.canonical_domain
  WHERE n.canonical_domain <> '' AND n.canonical_domain <> 'unknown';

  GET DIAGNOSTICS v_domains = ROW_COUNT;

  SELECT count(*) INTO v_unknown
  FROM public.product_extraction_queue
  WHERE public.product_extraction_queue_domain(url) = 'unknown';

  SELECT bucket_index,
         sum(active_extraction_jobs) AS active_extraction_jobs,
         sum(active_category_pages) AS active_category_pages
  INTO v_bad_bucket
  FROM (
    SELECT DISTINCT ON (run_id,canonical_domain)
      run_id,bucket_index,canonical_domain,active_extraction_jobs,active_category_pages
    FROM public.shard_data_migration_domain_assignments
    WHERE run_id=v_run_id
    ORDER BY run_id,canonical_domain,source_domain
  ) unique_domains
  GROUP BY bucket_index
  HAVING sum(active_extraction_jobs) > 3500
      OR sum(active_category_pages) > 12000
  ORDER BY bucket_index
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'worker_bucket_exceeds_capacity bucket=% extraction=% categories=%',
      v_bad_bucket.bucket_index,v_bad_bucket.active_extraction_jobs,v_bad_bucket.active_category_pages;
  END IF;

  INSERT INTO public.shard_data_migration_progress(
    run_id,shard_id,bucket_index,table_name,table_order
  )
  SELECT v_run_id,t.shard_id,t.bucket_index,x.table_name,x.table_order
  FROM public.shard_data_migration_targets t
  CROSS JOIN (VALUES
    ('site_profiles',1),
    ('site_catalog_profiles',2),
    ('site_crawl_jobs',3),
    ('site_categories',4),
    ('site_category_pages',5),
    ('site_crawl_candidates',6),
    ('product_extractions',7),
    ('product_extraction_runs',8),
    ('product_extraction_queue',9),
    ('product_enrichment_queue',10)
  ) AS x(table_name,table_order)
  WHERE t.enabled;

  SELECT count(*) INTO v_progress
  FROM public.shard_data_migration_progress WHERE run_id=v_run_id;

  UPDATE public.shard_data_migration_runs
  SET status='copying',source_domain_count=v_domains,unknown_queue_rows=v_unknown,
      started_at=now(),updated_at=now()
  WHERE run_id=v_run_id;

  RETURN jsonb_build_object(
    'run_id',v_run_id,
    'status','copying',
    'assignment_seed',p_seed,
    'source_domain_aliases',v_domains,
    'unknown_queue_rows_left_on_coordinator',v_unknown,
    'progress_tasks',v_progress,
    'copy_only',true,
    'source_rows_deleted',0
  );
END;
$function$;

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
    AND status='copying'
    AND (lease_until IS NULL OR lease_until < now())
  RETURNING lease_token INTO v_token;
  RETURN v_token;
END;
$function$;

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

  IF p_table_name = 'product_extraction_queue' THEN
    v_membership := 'EXISTS (SELECT 1 FROM public.shard_data_migration_domain_assignments a WHERE a.run_id=$1 AND a.shard_id=$2 AND a.canonical_domain=' || v_domain_expr || ')';
  ELSE
    v_membership := 'EXISTS (SELECT 1 FROM public.shard_data_migration_domain_assignments a WHERE a.run_id=$1 AND a.shard_id=$2 AND a.source_domain=' || v_domain_expr || ')';
  END IF;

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
    SELECT 1 FROM public.shard_data_migration_progress
    WHERE run_id=p_run_id AND NOT is_complete
  ) THEN
    RETURN false;
  END IF;
  UPDATE public.shard_data_migration_runs
  SET status='completed',completed_at=now(),
      lease_token=NULL,lease_until=NULL,last_error=NULL,updated_at=now()
  WHERE run_id=p_run_id AND lease_token=p_lease_token AND status='copying';
  RETURN FOUND;
END;
$function$;

REVOKE ALL ON FUNCTION public.verify_shard_data_migration_admin_token(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_shard_data_import_token(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.prepare_shard_data_migration(integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_shard_data_migration_run(uuid,integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.export_shard_data_migration_batch(uuid,uuid,text,text,text,integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.advance_shard_data_migration_progress(uuid,uuid,text,text,text,text,uuid,text,integer,boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.release_shard_data_migration_run(uuid,uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.complete_shard_data_migration_run(uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_shard_data_migration_admin_token(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_shard_data_import_token(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.prepare_shard_data_migration(integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_shard_data_migration_run(uuid,integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.export_shard_data_migration_batch(uuid,uuid,text,text,text,integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.advance_shard_data_migration_progress(uuid,uuid,text,text,text,text,uuid,text,integer,boolean) TO service_role;
GRANT EXECUTE ON FUNCTION public.release_shard_data_migration_run(uuid,uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.complete_shard_data_migration_run(uuid,uuid) TO service_role;
