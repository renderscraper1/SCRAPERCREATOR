-- Canary-gated product extraction dispatch for the distributed scraper cluster.
-- Global distributed mode stays OFF by default. Only explicitly allowlisted
-- domains can route while canary mode is enabled.
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

ALTER TABLE public.scraper_cluster_config
  ADD COLUMN IF NOT EXISTS canary_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS canary_domains text[] NOT NULL DEFAULT '{}'::text[];

CREATE OR REPLACE FUNCTION public.is_scraper_cluster_domain_enabled(p_domain text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public'
AS $function$
  SELECT coalesce(
    c.distributed_enabled
    OR (
      c.canary_enabled
      AND CASE
        WHEN lower(btrim(coalesce(p_domain,''))) LIKE 'http://%'
          OR lower(btrim(coalesce(p_domain,''))) LIKE 'https://%'
          THEN public.product_extraction_queue_domain(p_domain)
        ELSE lower(regexp_replace(
          split_part(split_part(btrim(coalesce(p_domain,'')), '/', 1), ':', 1),
          '^www[.]', '', 'i'
        ))
      END = ANY(c.canary_domains)
    ),
    false
  )
  FROM public.scraper_cluster_config c
  WHERE c.singleton;
$function$;

REVOKE ALL ON FUNCTION public.is_scraper_cluster_domain_enabled(text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_scraper_cluster_domain_enabled(text)
  TO service_role;

-- Canary mode is enforced inside the durable claim RPC as well as at
-- enqueue/receive endpoints, so pre-existing outbox rows for other domains
-- cannot leak into a restricted canary.
CREATE OR REPLACE FUNCTION public.claim_scraper_cluster_outbox(
  p_target_shard_id text,
  p_limit integer DEFAULT 10,
  p_lease_seconds integer DEFAULT 90
)
RETURNS SETOF public.scraper_cluster_outbox
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
SET lock_timeout TO '1500ms'
SET statement_timeout TO '10s'
AS $function$
DECLARE
  v_distributed boolean;
  v_canary boolean;
  v_domains text[];
BEGIN
  IF p_target_shard_id IS NULL OR length(p_target_shard_id) = 0 THEN
    RAISE EXCEPTION 'target shard is required';
  END IF;

  SELECT distributed_enabled, canary_enabled, canary_domains
  INTO v_distributed, v_canary, v_domains
  FROM public.scraper_cluster_config
  WHERE singleton;

  IF coalesce(v_distributed,false) IS NOT TRUE
     AND coalesce(v_canary,false) IS NOT TRUE THEN
    RETURN;
  END IF;

  UPDATE public.scraper_cluster_outbox
  SET status = CASE WHEN attempt_count >= max_attempts THEN 'dead' ELSE 'pending' END,
      lease_token = NULL,
      lease_until = NULL,
      last_error = coalesce(last_error, 'delivery_lease_expired'),
      updated_at = clock_timestamp()
  WHERE target_shard_id = p_target_shard_id
    AND event_type = 'product.extract'
    AND status = 'leased'
    AND lease_until < clock_timestamp()
    AND (
      v_distributed
      OR domain = ANY(coalesce(v_domains,'{}'::text[]))
    );

  RETURN QUERY
  WITH picked AS MATERIALIZED (
    SELECT event_id
    FROM public.scraper_cluster_outbox
    WHERE target_shard_id = p_target_shard_id
      AND event_type = 'product.extract'
      AND status = 'pending'
      AND available_at <= clock_timestamp()
      AND attempt_count < max_attempts
      AND (
        v_distributed
        OR domain = ANY(coalesce(v_domains,'{}'::text[]))
      )
    ORDER BY available_at, created_at, event_id
    FOR UPDATE SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 10), 50))
  ),
  claimed AS (
    UPDATE public.scraper_cluster_outbox event
    SET status = 'leased',
        attempt_count = event.attempt_count + 1,
        lease_token = gen_random_uuid(),
        lease_until = clock_timestamp() +
          make_interval(secs => greatest(15, least(coalesce(p_lease_seconds, 90), 900))),
        updated_at = clock_timestamp()
    FROM picked
    WHERE event.event_id = picked.event_id
    RETURNING event.*
  )
  SELECT claimed.* FROM claimed;
END;
$function$;

REVOKE ALL ON FUNCTION public.claim_scraper_cluster_outbox(text, integer, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_scraper_cluster_outbox(text, integer, integer)
  TO service_role;

-- Assign only domains that currently have central product work. Assignment is
-- sticky after first creation; adding workers does not silently rebalance.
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
      AND s.capabilities->>'autonomous_processing' = 'true'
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

-- Move a bounded, domain-fair batch from the central queue to the durable
-- coordinator outbox. Central queue attempts are not incremented at dispatch:
-- the worker's first local claim becomes attempt 1 and the existing result
-- materializer validates it against central attempts + 1.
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
     AND s.capabilities->>'autonomous_processing' = 'true'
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

-- Keep locally scheduled coordinator extraction workers away from domains with
-- an active distributed route, but preserve local processing when the cluster
-- is disabled or a canary route is outside the explicit allowlist.
CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  WITH stale_leases AS MATERIALIZED (
    SELECT q.id
    FROM public.product_extraction_queue q
    WHERE q.status = 'processing'
      AND q.locked_at < now() - interval '10 minutes'
      AND NOT (
        public.is_scraper_cluster_domain_enabled(public.product_extraction_queue_domain(q.url))
        AND EXISTS (
          SELECT 1 FROM public.scraper_cluster_domain_routes r
          WHERE r.domain = public.product_extraction_queue_domain(q.url)
            AND r.status = 'active'
        )
      )
    ORDER BY q.locked_at, q.id
    LIMIT 100
    FOR UPDATE OF q SKIP LOCKED
  )
  UPDATE public.product_extraction_queue q
  SET status = 'pending',
      locked_at = NULL,
      updated_at = now(),
      next_attempt_at = now() + interval '1 minute',
      last_error = coalesce(q.last_error, 'worker_lease_expired')
  FROM stale_leases stale
  WHERE q.id = stale.id;

  RETURN QUERY
  WITH active_domains AS MATERIALIZED (
    SELECT DISTINCT public.product_extraction_queue_domain(q.url) AS domain
    FROM public.product_extraction_queue q
    WHERE q.status = 'processing'
  ),
  pending_candidates AS MATERIALIZED (
    SELECT DISTINCT ON (public.product_extraction_queue_domain(q.url))
      q.id,
      public.product_extraction_queue_domain(q.url) AS domain,
      q.next_attempt_at,
      q.created_at,
      q.last_error
    FROM public.product_extraction_queue q
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
      AND NOT (
        public.is_scraper_cluster_domain_enabled(public.product_extraction_queue_domain(q.url))
        AND EXISTS (
          SELECT 1 FROM public.scraper_cluster_domain_routes r
          WHERE r.domain = public.product_extraction_queue_domain(q.url)
            AND r.status = 'active'
        )
      )
    ORDER BY
      public.product_extraction_queue_domain(q.url),
      CASE WHEN q.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      q.next_attempt_at,
      q.created_at,
      q.id
  ),
  one_per_domain AS MATERIALIZED (
    SELECT candidate.*
    FROM pending_candidates candidate
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains active
      WHERE active.domain = candidate.domain
    )
  ),
  picked AS MATERIALIZED (
    SELECT q.id, candidate.domain
    FROM public.product_extraction_queue q
    JOIN one_per_domain candidate
      ON candidate.id = q.id
    LEFT JOIN private.product_extraction_domain_claim_activity activity
      ON activity.domain = candidate.domain
    ORDER BY
      CASE WHEN candidate.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      coalesce(activity.last_claimed_at, '-infinity'::timestamptz),
      candidate.next_attempt_at,
      candidate.created_at,
      candidate.domain,
      q.id
    FOR UPDATE OF q SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  ),
  updated AS (
    UPDATE public.product_extraction_queue q
    SET status = 'processing',
        attempts = q.attempts + 1,
        locked_at = now(),
        updated_at = now()
    FROM picked
    WHERE q.id = picked.id
    RETURNING q.*
  ),
  activity_write AS (
    INSERT INTO private.product_extraction_domain_claim_activity(domain, last_claimed_at)
    SELECT DISTINCT public.product_extraction_queue_domain(u.url), now()
    FROM updated u
    ON CONFLICT (domain) DO UPDATE
      SET last_claimed_at = excluded.last_claimed_at
    RETURNING domain
  )
  SELECT updated.*
  FROM updated
  CROSS JOIN (SELECT count(*) FROM activity_write) activity_written;
END;
$function$;

CREATE OR REPLACE FUNCTION public.process_scraper_cluster_inbox_batch(p_limit integer DEFAULT 10)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public'
SET lock_timeout = '1500ms'
SET statement_timeout = '15s'
AS $function$
DECLARE
  v_event record;
  v_outcome jsonb;
  v_processed integer := 0;
  v_retried integer := 0;
BEGIN
  FOR v_event IN
    SELECT *
    FROM public.claim_scraper_cluster_inbox_events(
      greatest(1, least(coalesce(p_limit, 10), 50)),
      90
    )
  LOOP
    BEGIN
      v_outcome := public.materialize_scraper_cluster_inbox_event(
        v_event.event_id,
        v_event.materialization_lease_token
      );
      IF coalesce((v_outcome->>'materialized')::boolean, false) THEN
        v_processed := v_processed + 1;
      ELSE
        PERFORM public.release_scraper_cluster_inbox_event(
          v_event.event_id,
          v_event.materialization_lease_token,
          coalesce(v_outcome->>'reason', 'materialization_not_confirmed'),
          30
        );
        v_retried := v_retried + 1;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      PERFORM public.release_scraper_cluster_inbox_event(
        v_event.event_id,
        v_event.materialization_lease_token,
        left(SQLSTATE || ':' || SQLERRM, 1000),
        30
      );
      v_retried := v_retried + 1;
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'processed', v_processed,
    'retried', v_retried,
    'batch_limit', greatest(1, least(coalesce(p_limit, 10), 50))
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.process_scraper_cluster_inbox_batch(integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_scraper_cluster_inbox_batch(integer)
  TO service_role;

-- Scheduled jobs are installed inactive. Enable them only after canary
-- activation has been explicitly configured and verified.
DO $schedule$
DECLARE
  v_job_id bigint;
BEGIN
  -- Some isolated PostgreSQL CI databases do not install pg_cron. Production
  -- Supabase projects already have it enabled; when present, install dormant
  -- schedules so the operator must explicitly activate them after canary.
  IF to_regclass('cron.job') IS NOT NULL THEN
    FOR v_job_id IN
      SELECT jobid FROM cron.job
      WHERE jobname IN ('scraper-cluster-product-dispatcher','scraper-cluster-inbox-materializer')
    LOOP
      PERFORM cron.unschedule(v_job_id);
    END LOOP;

    v_job_id := cron.schedule(
      'scraper-cluster-product-dispatcher',
      '*/2 * * * *',
      'select public.dispatch_scraper_cluster_product_jobs(10);'
    );
    PERFORM cron.alter_job(v_job_id, active := false);

    v_job_id := cron.schedule(
      'scraper-cluster-inbox-materializer',
      '1-59/2 * * * *',
      'select public.process_scraper_cluster_inbox_batch(10);'
    );
    PERFORM cron.alter_job(v_job_id, active := false);
  END IF;
END
$schedule$;

RESET lock_timeout;
RESET statement_timeout;
