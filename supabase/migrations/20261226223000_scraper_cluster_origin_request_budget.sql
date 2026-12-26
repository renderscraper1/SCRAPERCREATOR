-- Shared per-domain request pacing for coordinator and all worker shards.
-- The coordinator owns this budget because it owns sticky domain-to-shard routes.

CREATE TABLE IF NOT EXISTS public.scraper_cluster_origin_request_budgets (
  domain text PRIMARY KEY
    CHECK (length(domain) BETWEEN 3 AND 253)
    CHECK (domain = lower(domain))
    CHECK (domain !~ '^www[.]')
    CHECK (domain !~ '[/?:#[:space:]]'),
  last_reserved_at timestamptz,
  next_allowed_at timestamptz NOT NULL DEFAULT '-infinity'::timestamptz,
  last_min_interval_ms integer NOT NULL DEFAULT 1000
    CHECK (last_min_interval_ms BETWEEN 1000 AND 86400000),
  policy_metadata jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(policy_metadata) = 'object'),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS scraper_cluster_origin_request_budgets_next_allowed_idx
  ON public.scraper_cluster_origin_request_budgets(next_allowed_at);

ALTER TABLE public.scraper_cluster_origin_request_budgets ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.scraper_cluster_origin_request_budgets FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE public.scraper_cluster_origin_request_budgets TO service_role;

CREATE OR REPLACE FUNCTION public.reserve_scraper_cluster_origin_request(
  p_domain text,
  p_min_interval_ms integer DEFAULT 1000,
  p_policy_metadata jsonb DEFAULT '{}'::jsonb,
  p_shard_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public'
SET lock_timeout = '1500ms'
SET statement_timeout = '3s'
AS $function$
DECLARE
  v_domain text;
  v_interval integer;
  v_metadata jsonb;
  v_now timestamptz;
  v_last_reserved timestamptz;
  v_next_allowed timestamptz;
  v_retry_ms bigint;
  v_route_shard_id text;
  v_route_status text;
BEGIN
  v_domain := lower(btrim(coalesce(p_domain, '')));
  v_domain := regexp_replace(v_domain, '^www[.]', '');

  IF v_domain IS NULL
     OR length(v_domain) < 3
     OR length(v_domain) > 253
     OR v_domain !~ '^[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$'
     OR v_domain LIKE '%..%'
     OR v_domain LIKE '%.-%'
     OR v_domain LIKE '%-.%' THEN
    RAISE EXCEPTION 'origin_request_budget_domain_invalid';
  END IF;

  IF p_min_interval_ms IS NULL
     OR p_min_interval_ms < 1000
     OR p_min_interval_ms > 86400000 THEN
    RAISE EXCEPTION 'origin_request_budget_interval_out_of_range';
  END IF;

  IF jsonb_typeof(coalesce(p_policy_metadata, '{}'::jsonb)) <> 'object'
     OR pg_column_size(coalesce(p_policy_metadata, '{}'::jsonb)) > 4096 THEN
    RAISE EXCEPTION 'origin_request_budget_policy_metadata_invalid';
  END IF;

  -- Ownership is validated inside this same transaction as the budget
  -- reservation. A worker cannot reserve a domain owned by a different shard,
  -- and a coordinator-local call cannot race a routed domain's worker.
  SELECT shard_id, status
    INTO v_route_shard_id, v_route_status
  FROM public.scraper_cluster_domain_routes
  WHERE domain = v_domain
  FOR SHARE;

  IF FOUND THEN
    IF v_route_status <> 'active'
       OR p_shard_id IS NULL
       OR v_route_shard_id IS DISTINCT FROM p_shard_id THEN
      RAISE EXCEPTION 'origin_request_budget_shard_does_not_own_domain';
    END IF;
  ELSIF p_shard_id IS NOT NULL THEN
    RAISE EXCEPTION 'origin_request_budget_domain_route_missing';
  END IF;

  v_interval := p_min_interval_ms;
  v_metadata := coalesce(p_policy_metadata, '{}'::jsonb);
  v_now := clock_timestamp();

  INSERT INTO public.scraper_cluster_origin_request_budgets(domain)
  VALUES (v_domain)
  ON CONFLICT (domain) DO NOTHING;

  SELECT last_reserved_at, next_allowed_at
    INTO v_last_reserved, v_next_allowed
  FROM public.scraper_cluster_origin_request_budgets
  WHERE domain = v_domain
  FOR UPDATE;

  -- Re-evaluate a changed, stricter policy against the previous reservation.
  IF v_last_reserved IS NOT NULL THEN
    v_next_allowed := greatest(
      v_next_allowed,
      v_last_reserved + make_interval(secs => v_interval::double precision / 1000.0)
    );
  END IF;

  IF v_next_allowed > v_now THEN
    v_retry_ms := greatest(
      1,
      ceil(extract(epoch FROM (v_next_allowed - v_now)) * 1000)::bigint
    );
    UPDATE public.scraper_cluster_origin_request_budgets
    SET next_allowed_at = v_next_allowed,
        last_min_interval_ms = v_interval,
        policy_metadata = v_metadata,
        updated_at = v_now
    WHERE domain = v_domain;

    RETURN jsonb_build_object(
      'granted', false,
      'domain', v_domain,
      'retry_after_ms', v_retry_ms,
      'next_allowed_at', v_next_allowed,
      'min_interval_ms', v_interval
    );
  END IF;

  v_next_allowed := v_now +
    make_interval(secs => v_interval::double precision / 1000.0);

  UPDATE public.scraper_cluster_origin_request_budgets
  SET last_reserved_at = v_now,
      next_allowed_at = v_next_allowed,
      last_min_interval_ms = v_interval,
      policy_metadata = v_metadata,
      updated_at = v_now
  WHERE domain = v_domain;

  RETURN jsonb_build_object(
    'granted', true,
    'domain', v_domain,
    'reserved_at', v_now,
    'next_allowed_at', v_next_allowed,
    'min_interval_ms', v_interval
  );
END;
$function$;

COMMENT ON FUNCTION public.reserve_scraper_cluster_origin_request(text, integer, jsonb, text) IS
  'Atomically reserves one request slot per normalized domain across coordinator and all shards. The largest of the default 1-second gap, Crawl-delay and Request-rate-derived gap is applied. Visit-time and Content-Signal are retained as policy metadata.';

REVOKE ALL ON FUNCTION public.reserve_scraper_cluster_origin_request(text, integer, jsonb, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_scraper_cluster_origin_request(text, integer, jsonb, text)
  TO service_role;


CREATE OR REPLACE FUNCTION public.defer_scraper_cluster_product_task(
  p_task_id uuid,
  p_domain text,
  p_url text,
  p_shard_id text,
  p_retry_after_seconds integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'public'
SET lock_timeout = '1500ms'
SET statement_timeout = '3s'
AS $function$
DECLARE
  v_domain text;
  v_owner_shard text;
  v_route_status text;
  v_next_attempt timestamptz;
BEGIN
  v_domain := lower(regexp_replace(btrim(coalesce(p_domain, '')), '^www[.]', ''));
  IF p_task_id IS NULL OR p_shard_id IS NULL OR length(p_shard_id) > 48
     OR p_url IS NULL OR length(p_url) > 2048
     OR v_domain !~ '^[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$'
     OR v_domain LIKE '%..%' THEN
    RAISE EXCEPTION 'cluster_product_defer_identity_invalid';
  END IF;
  IF p_retry_after_seconds IS NULL OR p_retry_after_seconds < 1 OR p_retry_after_seconds > 86400 THEN
    RAISE EXCEPTION 'cluster_product_defer_delay_out_of_range';
  END IF;

  SELECT shard_id, status INTO v_owner_shard, v_route_status
  FROM public.scraper_cluster_domain_routes
  WHERE domain = v_domain
  FOR SHARE;

  IF NOT FOUND OR v_route_status <> 'active' OR v_owner_shard <> p_shard_id THEN
    RAISE EXCEPTION 'cluster_product_defer_shard_does_not_own_domain';
  END IF;

  UPDATE public.product_extraction_queue q
  SET status = 'pending',
      locked_at = NULL,
      last_error = 'origin_rate_limited_deferred',
      next_attempt_at = clock_timestamp() + make_interval(secs => p_retry_after_seconds),
      updated_at = clock_timestamp()
  WHERE q.id = p_task_id
    AND q.url = p_url
    AND q.status = 'processing'
    AND public.product_extraction_queue_domain(q.url) = v_domain
  RETURNING q.next_attempt_at INTO v_next_attempt;

  IF v_next_attempt IS NULL THEN
    RAISE EXCEPTION 'cluster_product_defer_task_not_processing_or_identity_mismatch';
  END IF;

  RETURN jsonb_build_object(
    'deferred', true,
    'task_id', p_task_id,
    'domain', v_domain,
    'retry_after_seconds', p_retry_after_seconds,
    'next_attempt_at', v_next_attempt,
    'attempt_count_preserved', true
  );
END;
$function$;

COMMENT ON FUNCTION public.defer_scraper_cluster_product_task(uuid, text, text, text, integer) IS
  'Returns a distributed extraction task to pending without consuming a product attempt when the shared origin request budget says to wait. Only the sticky domain owner shard may defer it.';

REVOKE ALL ON FUNCTION public.defer_scraper_cluster_product_task(uuid, text, text, text, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.defer_scraper_cluster_product_task(uuid, text, text, text, integer)
  TO service_role;
