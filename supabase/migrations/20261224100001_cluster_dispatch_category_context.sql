-- Include validated catalog category context in product extraction commands.
-- The worker persists it as JSON metadata rather than copying the coordinator
-- category_id into a worker-local foreign key.
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

CREATE OR REPLACE FUNCTION public.dispatch_scraper_cluster_product_jobs(p_limit integer DEFAULT 10)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public'
SET lock_timeout = '1500ms'
SET statement_timeout = '10s'
AS $function$
DECLARE
  v_enabled boolean;
  v_dispatched integer := 0;
  v_recovered integer := 0;
BEGIN
  -- One dispatcher at a time preserves the one-in-flight-task-per-domain rule
  -- across different queue rows as well as across cron overlap.
  IF NOT pg_try_advisory_xact_lock(hashtextextended('scraper_cluster_product_dispatch', 0)) THEN
    RETURN 0;
  END IF;

  SELECT distributed_enabled OR canary_enabled
  INTO v_enabled
  FROM public.scraper_cluster_config
  WHERE singleton;

  IF v_enabled IS DISTINCT FROM true THEN
    RETURN 0;
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION 'cluster_product_dispatch_limit_invalid';
  END IF;

  PERFORM public.assign_scraper_cluster_product_routes(least(p_limit * 4, 400));

  -- Recover expired command leases even if the owning worker is offline. If
  -- delivery exhausted its retries, release the matching central task so the
  -- same task UUID/attempt can be re-enqueued; worker persistence is idempotent.
  UPDATE public.scraper_cluster_outbox
  SET status=CASE WHEN attempt_count >= max_attempts THEN 'dead' ELSE 'pending' END,
      lease_token=NULL,
      lease_until=NULL,
      last_error=coalesce(last_error,'product_command_lease_expired'),
      updated_at=now()
  WHERE event_type='product.extract'
    AND status='leased'
    AND lease_until < now();

  UPDATE public.product_extraction_queue q
  SET status='pending',
      locked_at=NULL,
      last_error=coalesce(q.last_error,'cluster_command_delivery_exhausted'),
      next_attempt_at=now(),
      updated_at=now()
  FROM public.scraper_cluster_outbox o
  WHERE q.status='processing'
    AND q.locked_at < now() - interval '10 minutes'
    AND o.idempotency_key='product-extraction-command:'||q.id::text||':'||(q.attempts+1)::text
    AND o.event_type='product.extract'
    AND o.domain=public.product_extraction_queue_domain(q.url)
    AND o.payload->>'task_id'=q.id::text
    AND o.payload->>'url'=q.url
    AND o.status='dead';
  GET DIAGNOSTICS v_recovered = ROW_COUNT;

  WITH active_domains AS MATERIALIZED (
    SELECT DISTINCT public.product_extraction_queue_domain(q.url) AS domain
    FROM public.product_extraction_queue q
    WHERE q.status = 'processing'
  ),
  one_per_domain AS MATERIALIZED (
    SELECT DISTINCT ON (public.product_extraction_queue_domain(q.url))
      q.id,
      public.product_extraction_queue_domain(q.url) AS domain
    FROM public.product_extraction_queue q
    JOIN public.scraper_cluster_domain_routes r
      ON r.domain = public.product_extraction_queue_domain(q.url)
     AND r.status = 'active'
    JOIN public.scraper_cluster_shards s
      ON s.shard_id = r.shard_id
     AND s.status = 'healthy'
     AND s.schema_version = (SELECT schema_version FROM public.scraper_cluster_config WHERE singleton)
     AND s.heartbeat_at > now() - interval '120 seconds'
     AND public.is_scraper_cluster_worker_dispatch_ready(
       s.capabilities,
       (SELECT distributed_enabled FROM public.scraper_cluster_config WHERE singleton),
       (SELECT canary_enabled FROM public.scraper_cluster_config WHERE singleton)
     )
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
      AND public.is_scraper_cluster_domain_enabled(public.product_extraction_queue_domain(q.url))
      AND NOT EXISTS (
        SELECT 1 FROM active_domains a
        WHERE a.domain = public.product_extraction_queue_domain(q.url)
      )
    ORDER BY public.product_extraction_queue_domain(q.url),q.next_attempt_at,q.created_at,q.id
  ),
  candidates AS MATERIALIZED (
    SELECT
      q.id,
      q.url,
      q.category_id,
      q.discovered_from,
      q.attempts,
      q.max_attempts,
      public.product_extraction_queue_domain(q.url) AS domain,
      r.shard_id,
      'product-extraction-command:' || q.id::text || ':' || (q.attempts + 1)::text AS command_key,
      CASE
        WHEN sc.id IS NULL THEN NULL
        WHEN nullif(btrim(sc.name),'') IS NULL
          AND coalesce(jsonb_array_length(
            CASE WHEN jsonb_typeof(sc.signals->'breadcrumb_path')='array'
              THEN sc.signals->'breadcrumb_path' ELSE '[]'::jsonb END
          ),0)=0 THEN NULL
        ELSE jsonb_build_object(
          'category_id',sc.id,
          'category_name',sc.name,
          'category_url',sc.canonical_url,
          'breadcrumb_path',CASE
            WHEN jsonb_typeof(sc.signals->'breadcrumb_path')='array'
              THEN sc.signals->'breadcrumb_path'
            ELSE '[]'::jsonb
          END,
          'breadcrumb_source',coalesce(sc.signals->>'breadcrumb_source','validated_catalog_listing')
        )
      END AS category_context
    FROM one_per_domain picked
    JOIN public.product_extraction_queue q ON q.id=picked.id
    JOIN public.scraper_cluster_domain_routes r
      ON r.domain = picked.domain
     AND r.status = 'active'
    LEFT JOIN public.site_categories sc
      ON sc.id=q.category_id
     AND sc.domain=picked.domain
    ORDER BY q.next_attempt_at,q.created_at,q.id
    FOR UPDATE OF q SKIP LOCKED
    LIMIT p_limit
  ),
  enqueued AS (
    INSERT INTO public.scraper_cluster_outbox(
      idempotency_key, target_shard_id, event_type, domain, payload
    )
    SELECT
      c.command_key,
      c.shard_id,
      'product.extract',
      c.domain,
      jsonb_build_object(
        'task_id', c.id,
        'url', c.url,
        'starting_attempts', c.attempts,
        'max_attempts', c.max_attempts,
        'discovered_from',c.discovered_from,
        'category_context',c.category_context
      )
    FROM candidates c
    ON CONFLICT (idempotency_key) DO UPDATE
      SET status='pending',
          attempt_count=0,
          available_at=now(),
          lease_token=NULL,
          lease_until=NULL,
          last_error=NULL,
          updated_at=now()
      WHERE public.scraper_cluster_outbox.target_shard_id=excluded.target_shard_id
        AND public.scraper_cluster_outbox.event_type=excluded.event_type
        AND public.scraper_cluster_outbox.domain=excluded.domain
        AND public.scraper_cluster_outbox.payload=excluded.payload
        AND public.scraper_cluster_outbox.status IN ('delivered','dead')
    RETURNING idempotency_key
  ),
  marked AS (
    UPDATE public.product_extraction_queue q
    SET status = 'processing',
        locked_at = now(),
        updated_at = now()
    FROM candidates c
    WHERE q.id = c.id
      AND (
        c.command_key IN (SELECT idempotency_key FROM enqueued)
        OR EXISTS (
          SELECT 1
          FROM public.scraper_cluster_outbox o
          WHERE o.idempotency_key = c.command_key
            AND o.target_shard_id = c.shard_id
            AND o.event_type = 'product.extract'
            AND o.domain = c.domain
            AND o.payload = jsonb_build_object(
              'task_id', c.id,
              'url', c.url,
              'starting_attempts', c.attempts,
              'max_attempts', c.max_attempts,
              'discovered_from',c.discovered_from,
              'category_context',c.category_context
            )
        )
      )
    RETURNING q.id
  )
  SELECT count(*)::integer INTO v_dispatched FROM marked;

  RETURN v_dispatched;
END;
$function$;

REVOKE ALL ON FUNCTION public.dispatch_scraper_cluster_product_jobs(integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.dispatch_scraper_cluster_product_jobs(integer)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
