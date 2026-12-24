-- Break the first-tick readiness cycle without weakening the global gate.
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

-- A canary is an explicitly allowlisted pre-production stage. It may route
-- to a worker whose command consumer and result publisher are configured and
-- whose runtime cron is active, even before its first successful cycle.
-- Global distribution requires the separate autonomous_processing proof.
CREATE OR REPLACE FUNCTION public.is_scraper_cluster_worker_dispatch_ready(
  p_capabilities jsonb,
  p_distributed_enabled boolean,
  p_canary_enabled boolean
)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = 'pg_catalog', 'public'
AS $function$
  SELECT coalesce(
    CASE
      WHEN coalesce(p_distributed_enabled,false)
        THEN p_capabilities->>'autonomous_processing' = 'true'
      WHEN coalesce(p_canary_enabled,false)
        THEN p_capabilities->>'runtime_ready' = 'true'
      ELSE false
    END,
    false
  );
$function$;

REVOKE ALL ON FUNCTION public.is_scraper_cluster_worker_dispatch_ready(jsonb,boolean,boolean)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_scraper_cluster_worker_dispatch_ready(jsonb,boolean,boolean)
  TO service_role;

CREATE OR REPLACE FUNCTION public.assign_scraper_cluster_product_routes(p_limit integer DEFAULT 100)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public', 'extensions'
SET lock_timeout = '1500ms'
SET statement_timeout = '10s'
AS $function$
DECLARE
  v_assigned integer := 0;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 1000 THEN
    RAISE EXCEPTION 'cluster_route_assignment_limit_invalid';
  END IF;

  WITH config AS MATERIALIZED (
    SELECT distributed_enabled, canary_enabled, canary_domains, schema_version
    FROM public.scraper_cluster_config
    WHERE singleton
  ),
  domains AS MATERIALIZED (
    SELECT DISTINCT public.product_extraction_queue_domain(q.url) AS domain
    FROM public.product_extraction_queue q
    CROSS JOIN config c
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
      AND (
        c.distributed_enabled
        OR (c.canary_enabled AND
            public.product_extraction_queue_domain(q.url) = ANY(c.canary_domains))
      )
      AND NOT EXISTS (
        SELECT 1
        FROM public.scraper_cluster_domain_routes r
        WHERE r.domain = public.product_extraction_queue_domain(q.url)
      )
    ORDER BY 1
    LIMIT p_limit
  ),
  eligible AS MATERIALIZED (
    SELECT s.shard_id, s.capacity_weight
    FROM public.scraper_cluster_shards s
    CROSS JOIN config c
    WHERE s.status = 'healthy'
      AND s.schema_version = c.schema_version
      AND s.heartbeat_at > now() - interval '120 seconds'
      AND public.is_scraper_cluster_worker_dispatch_ready(
        s.capabilities, c.distributed_enabled, c.canary_enabled
      )
      AND s.capacity_weight > 0
  ),
  scored AS MATERIALIZED (
    SELECT
      d.domain,
      s.shard_id,
      -ln(
        (
          (('x' || substr(encode(
            extensions.digest(convert_to(d.domain || E'\n' || s.shard_id, 'UTF8'), 'sha256'),
            'hex'
          ), 1, 13))::bit(52)::bigint)::double precision + 1.0
        ) / 4503599627370497.0
      ) / s.capacity_weight AS score
    FROM domains d
    CROSS JOIN eligible s
  ),
  winners AS (
    SELECT domain, shard_id
    FROM (
      SELECT domain, shard_id,
        row_number() OVER (PARTITION BY domain ORDER BY score, shard_id) AS position
      FROM scored
    ) ranked
    WHERE position = 1
  ),
  inserted AS (
    INSERT INTO public.scraper_cluster_domain_routes(
      domain, shard_id, route_epoch, routing_algorithm, assignment_reason, status
    )
    SELECT domain, shard_id, 1, 'weighted_rendezvous_v1', 'first_assignment', 'active'
    FROM winners
    ON CONFLICT (domain) DO NOTHING
    RETURNING domain
  )
  SELECT count(*)::integer INTO v_assigned FROM inserted;

  RETURN v_assigned;
END;
$function$;

REVOKE ALL ON FUNCTION public.assign_scraper_cluster_product_routes(integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assign_scraper_cluster_product_routes(integer)
  TO service_role;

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
      q.attempts,
      q.max_attempts,
      public.product_extraction_queue_domain(q.url) AS domain,
      r.shard_id,
      'product-extraction-command:' || q.id::text || ':' || (q.attempts + 1)::text AS command_key
    FROM one_per_domain picked
    JOIN public.product_extraction_queue q ON q.id=picked.id
    JOIN public.scraper_cluster_domain_routes r
      ON r.domain = picked.domain
     AND r.status = 'active'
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
        'max_attempts', c.max_attempts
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
              'max_attempts', c.max_attempts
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
