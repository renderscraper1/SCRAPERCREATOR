-- Distributed Supabase control plane: registry, sticky domain routes and event transport.
-- Safe defaults: distributed routing is OFF and no worker shard is registered.
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

CREATE TABLE IF NOT EXISTS public.scraper_cluster_config (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  distributed_enabled boolean NOT NULL DEFAULT false,
  protocol_version integer NOT NULL DEFAULT 1 CHECK (protocol_version > 0),
  schema_version integer NOT NULL DEFAULT 1 CHECK (schema_version > 0),
  max_shards integer NOT NULL DEFAULT 100 CHECK (max_shards BETWEEN 1 AND 500),
  updated_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.scraper_cluster_config(singleton, distributed_enabled, protocol_version, schema_version, max_shards)
VALUES (true, false, 1, 1, 100)
ON CONFLICT (singleton) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.scraper_cluster_shards (
  shard_id text PRIMARY KEY CHECK (shard_id ~ '^[a-z][a-z0-9_-]{1,47}$'),
  project_ref text NOT NULL UNIQUE CHECK (project_ref ~ '^[a-z0-9]{20}$'),
  project_url text NOT NULL CHECK (project_url ~ '^https://[a-z0-9]{20}\.supabase\.co/?$'),
  region text NOT NULL CHECK (length(region) BETWEEN 2 AND 64),
  status text NOT NULL DEFAULT 'provisioning'
    CHECK (status IN ('provisioning','healthy','degraded','draining','offline','disabled')),
  schema_version integer NOT NULL DEFAULT 0 CHECK (schema_version >= 0),
  worker_version text NOT NULL DEFAULT '',
  capacity_weight numeric(8,3) NOT NULL DEFAULT 1 CHECK (capacity_weight > 0 AND capacity_weight <= 1000),
  token_hash text NOT NULL CHECK (token_hash ~ '^[a-f0-9]{64}$'),
  capabilities jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(capabilities) = 'object'),
  last_health jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(last_health) = 'object'),
  heartbeat_at timestamptz,
  last_error text,
  registered_at timestamptz NOT NULL DEFAULT now(),
  disabled_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS scraper_cluster_shards_healthy_idx
  ON public.scraper_cluster_shards(schema_version, status, shard_id)
  WHERE status = 'healthy';

CREATE TABLE IF NOT EXISTS public.scraper_cluster_domain_routes (
  domain text PRIMARY KEY CHECK (length(domain) BETWEEN 3 AND 253),
  shard_id text NOT NULL REFERENCES public.scraper_cluster_shards(shard_id) ON DELETE RESTRICT,
  route_epoch bigint NOT NULL DEFAULT 1 CHECK (route_epoch > 0),
  routing_algorithm text NOT NULL DEFAULT 'weighted_rendezvous_v1',
  assignment_reason text NOT NULL DEFAULT 'first_assignment'
    CHECK (assignment_reason IN ('first_assignment','manual_rebalance','recovery')),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','draining','blocked')),
  assigned_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS scraper_cluster_domain_routes_shard_idx
  ON public.scraper_cluster_domain_routes(shard_id, status, domain);

CREATE TABLE IF NOT EXISTS public.scraper_cluster_outbox (
  event_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  idempotency_key text NOT NULL UNIQUE CHECK (length(idempotency_key) BETWEEN 1 AND 240),
  target_shard_id text NOT NULL REFERENCES public.scraper_cluster_shards(shard_id) ON DELETE RESTRICT,
  event_type text NOT NULL CHECK (length(event_type) BETWEEN 1 AND 100),
  domain text NOT NULL CHECK (length(domain) BETWEEN 3 AND 253),
  payload jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(payload) = 'object'),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','leased','delivered','dead')),
  attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
  max_attempts integer NOT NULL DEFAULT 8 CHECK (max_attempts BETWEEN 1 AND 30),
  available_at timestamptz NOT NULL DEFAULT now(),
  lease_token uuid,
  lease_until timestamptz,
  last_error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  delivered_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (
    (status = 'leased' AND lease_token IS NOT NULL AND lease_until IS NOT NULL)
    OR (status <> 'leased' AND lease_token IS NULL AND lease_until IS NULL)
  )
);

CREATE INDEX IF NOT EXISTS scraper_cluster_outbox_claim_idx
  ON public.scraper_cluster_outbox(target_shard_id, available_at, created_at)
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS scraper_cluster_outbox_expired_lease_idx
  ON public.scraper_cluster_outbox(target_shard_id, lease_until)
  WHERE status = 'leased';

CREATE TABLE IF NOT EXISTS public.scraper_cluster_inbox (
  event_id uuid PRIMARY KEY,
  source_shard_id text NOT NULL REFERENCES public.scraper_cluster_shards(shard_id) ON DELETE RESTRICT,
  event_type text NOT NULL CHECK (length(event_type) BETWEEN 1 AND 100),
  domain text NOT NULL CHECK (length(domain) BETWEEN 3 AND 253),
  payload jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(payload) = 'object'),
  received_at timestamptz NOT NULL DEFAULT now(),
  processed_at timestamptz,
  processing_error text
);

CREATE INDEX IF NOT EXISTS scraper_cluster_inbox_unprocessed_idx
  ON public.scraper_cluster_inbox(received_at, source_shard_id)
  WHERE processed_at IS NULL;

-- These tables are internal control-plane state. No browser/client role can access them.
ALTER TABLE public.scraper_cluster_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.scraper_cluster_shards ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.scraper_cluster_domain_routes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.scraper_cluster_outbox ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.scraper_cluster_inbox ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.scraper_cluster_config FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.scraper_cluster_shards FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.scraper_cluster_domain_routes FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.scraper_cluster_outbox FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.scraper_cluster_inbox FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.scraper_cluster_config TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.scraper_cluster_shards TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.scraper_cluster_domain_routes TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.scraper_cluster_outbox TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.scraper_cluster_inbox TO service_role;

CREATE OR REPLACE FUNCTION public.claim_scraper_cluster_outbox(
  p_target_shard_id text,
  p_limit integer DEFAULT 10,
  p_lease_seconds integer DEFAULT 90
)
RETURNS SETOF public.scraper_cluster_outbox
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
BEGIN
  IF p_target_shard_id IS NULL OR length(p_target_shard_id) = 0 THEN
    RAISE EXCEPTION 'target shard is required';
  END IF;

  -- Reclaim expired leases. Exhausted events become terminal instead of looping forever.
  UPDATE public.scraper_cluster_outbox
  SET status = CASE WHEN attempt_count >= max_attempts THEN 'dead' ELSE 'pending' END,
      lease_token = NULL,
      lease_until = NULL,
      last_error = coalesce(last_error, 'delivery_lease_expired'),
      updated_at = clock_timestamp()
  WHERE target_shard_id = p_target_shard_id
    AND status = 'leased'
    AND lease_until < clock_timestamp();

  RETURN QUERY
  WITH picked AS MATERIALIZED (
    SELECT event_id
    FROM public.scraper_cluster_outbox
    WHERE target_shard_id = p_target_shard_id
      AND status = 'pending'
      AND available_at <= clock_timestamp()
      AND attempt_count < max_attempts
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

COMMENT ON FUNCTION public.claim_scraper_cluster_outbox(text, integer, integer) IS
  'Claims coordinator outbox events for one shard with SKIP LOCKED, bounded leases, fencing tokens and retry limits. Delivery is at-least-once; consumers must be idempotent.';

REVOKE ALL ON FUNCTION public.claim_scraper_cluster_outbox(text, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_scraper_cluster_outbox(text, integer, integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;
