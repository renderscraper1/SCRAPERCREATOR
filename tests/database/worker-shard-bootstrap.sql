DO $test$
DECLARE
  public_table_count integer;
  public_rls_count integer;
  active_backlog integer;
  backlog_hard_limit integer;
  backlog_initialized boolean;
BEGIN
  IF to_regclass('public.site_profiles') IS NULL
     OR to_regclass('public.site_crawl_jobs') IS NULL
     OR to_regclass('public.site_categories') IS NULL
     OR to_regclass('public.site_category_pages') IS NULL
     OR to_regclass('public.site_crawl_candidates') IS NULL
     OR to_regclass('public.site_catalog_profiles') IS NULL
     OR to_regclass('public.product_extractions') IS NULL
     OR to_regclass('public.product_extraction_queue') IS NULL
     OR to_regclass('public.product_extraction_runs') IS NULL
     OR to_regclass('public.product_enrichment_queue') IS NULL
     OR to_regclass('public.product_extractions_enriched') IS NULL THEN
    RAISE EXCEPTION 'worker shard schema is incomplete';
  END IF;

  IF to_regclass('private.scraper_worker_runtime') IS NULL
     OR to_regclass('private.scraper_worker_domain_ownership') IS NULL
     OR to_regclass('private.worker_auth_tokens') IS NULL THEN
    RAISE EXCEPTION 'worker runtime, domain ownership or auth tables are missing';
  END IF;

  SELECT count(*) INTO public_table_count
  FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relkind='r';
  SELECT count(*) INTO public_rls_count
  FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relkind='r' AND c.relrowsecurity;
  IF public_table_count=0 OR public_table_count<>public_rls_count THEN
    RAISE EXCEPTION 'every public worker table must have RLS enabled (% of %)',public_rls_count,public_table_count;
  END IF;

  IF has_table_privilege('anon','public.product_extractions','SELECT')
     OR has_table_privilege('authenticated','public.product_extractions','SELECT')
     OR has_table_privilege('anon','public.site_crawl_candidates','SELECT')
     OR has_table_privilege('authenticated','public.site_crawl_candidates','SELECT') THEN
    RAISE EXCEPTION 'browser roles must not read worker extraction or crawl data';
  END IF;

  IF NOT has_function_privilege('service_role','public.claim_product_extraction_jobs(integer)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.claim_site_crawl_jobs(integer)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.claim_site_category_pages(integer)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.verify_extractor_worker_token(text)','EXECUTE') THEN
    RAISE EXCEPTION 'backend service_role is missing required worker RPC privileges';
  END IF;

  IF public.verify_extractor_worker_token('not-a-valid-worker-token') THEN
    RAISE EXCEPTION 'an unknown worker token must be rejected';
  END IF;

  IF (SELECT status FROM private.scraper_worker_runtime WHERE singleton) <> 'standby' THEN
    RAISE EXCEPTION 'new worker shards must start in standby';
  END IF;
  IF (SELECT max_active_extraction_jobs FROM private.scraper_worker_runtime WHERE singleton) <> 2500 THEN
    RAISE EXCEPTION 'worker extraction cap must default to 2500';
  END IF;
  IF (SELECT count(*) FROM private.scraper_worker_domain_ownership) <> 0 THEN
    RAISE EXCEPTION 'worker bootstrap must not preassign any domains';
  END IF;
  IF (SELECT count(*) FROM private.worker_auth_tokens WHERE is_active) <> 0 THEN
    RAISE EXCEPTION 'worker auth tokens must only be provisioned during coordinator registration';
  END IF;

  IF (SELECT count(*) FROM public.product_extractions) <> 0
     OR (SELECT count(*) FROM public.product_extraction_queue) <> 0
     OR (SELECT count(*) FROM public.site_crawl_candidates) <> 0
     OR (SELECT count(*) FROM public.site_category_pages) <> 0 THEN
    RAISE EXCEPTION 'worker bootstrap must not copy production rows';
  END IF;

  IF to_regclass('public.scraper_cluster_config') IS NOT NULL THEN
    RAISE EXCEPTION 'coordinator control-plane tables must not be installed on worker shards';
  END IF;
  IF to_regclass('public.product_extraction_gtin_identity_review') IS NOT NULL THEN
    RAISE EXCEPTION 'deferred GTIN identity migration must not be installed on worker shards';
  END IF;

  IF to_regclass('cron.job') IS NOT NULL THEN
    RAISE EXCEPTION 'worker bootstrap must not install a cron scheduler';
  END IF;

  SELECT initialized,active_count,hard_limit
  INTO backlog_initialized,active_backlog,backlog_hard_limit
  FROM private.product_extraction_queue_backlog_state
  WHERE singleton;
  IF backlog_initialized IS DISTINCT FROM true OR active_backlog<>0 OR backlog_hard_limit<>10000 THEN
    RAISE EXCEPTION 'empty worker backlog counter must be initialized exactly at zero with the hard limit fixed at 10000';
  END IF;
END;
$test$;

SELECT 'worker shard bootstrap schema, RLS, empty standby state and no-scheduler assertions passed' AS result;
