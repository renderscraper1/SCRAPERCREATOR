-- Authenticated, typed shared-brain API for independent SCRAPERCREATOR agents.
-- All public RPCs are SECURITY DEFINER with a pinned search_path. They derive identity
-- only from the verified JWT subject in PostgREST's transaction-scoped request context, check the private connection registry and capabilities, and
-- never expose table-level grants or accept a caller-supplied actor identity.
-- The MCP Edge Function will call these RPCs with a caller-scoped Supabase Auth client.

-- Explicit lease release and re-claim fencing.
ALTER TABLE private.agent_task_leases
  ADD COLUMN IF NOT EXISTS released_at timestamptz;

INSERT INTO private.agent_role_capabilities (role_key, capability)
VALUES
  ('coordinator', 'task.lease.release'),
  ('security_auditor', 'task.lease.release'),
  ('data_architect', 'task.lease.release'),
  ('worker', 'task.lease.release'),
  ('worker', 'task.status.update')
ON CONFLICT (role_key, capability) DO NOTHING;

-- Dedicated function owner: no login, no membership for client roles, no RLS bypass.
DO $role$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'agent_gateway_owner') THEN
    CREATE ROLE agent_gateway_owner NOLOGIN NOBYPASSRLS;
  ELSE
    ALTER ROLE agent_gateway_owner NOLOGIN NOBYPASSRLS;
  END IF;
END;
$role$;

-- Supabase's managed Postgres creates an ADMIN membership from postgres to
-- each custom role with INHERIT=false and SET=false. Enable only SET ROLE so
-- postgres can transfer function ownership; do not let it inherit gateway
-- permissions. Keep agent_gateway_owner NOLOGIN and NOBYPASSRLS.
GRANT agent_gateway_owner TO postgres WITH INHERIT FALSE;
GRANT agent_gateway_owner TO postgres WITH SET TRUE;

GRANT USAGE ON SCHEMA private, public, extensions TO agent_gateway_owner;
-- PostgreSQL requires CREATE on a function's schema when transferring ownership.
-- This is temporary and revoked immediately after the ownership transfer below.
GRANT CREATE ON SCHEMA private, public TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION extensions.digest(bytea, text) TO agent_gateway_owner;

GRANT SELECT ON TABLE
  private.agent_roles,
  private.agent_role_capabilities,
  private.agent_principals,
  private.agent_connections
TO agent_gateway_owner;

GRANT SELECT, INSERT, UPDATE ON TABLE
  private.agent_task_leases,
  private.agent_write_requests,
  private.agent_continuity_state,
  private.agent_continuity_tasks
TO agent_gateway_owner;

GRANT SELECT, INSERT ON TABLE
  private.agent_activity_log,
  private.agent_continuity_events,
  private.agent_continuity_checkpoints
TO agent_gateway_owner;

GRANT USAGE, SELECT ON SEQUENCE
  private.agent_continuity_checkpoints_checkpoint_id_seq
TO agent_gateway_owner;

GRANT EXECUTE ON FUNCTION private.get_agent_startup_packet(text, text)
TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION private.record_agent_continuity_event(text, text, text, jsonb, text, text, jsonb, text[])
TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION private.save_agent_continuity_checkpoint(text, jsonb)
TO agent_gateway_owner;

-- Registry table RLS policies: the dedicated function owner gets only required operations.
DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_roles;
CREATE POLICY agent_gateway_owner_select ON private.agent_roles
  FOR SELECT TO agent_gateway_owner USING (true);

DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_role_capabilities;
CREATE POLICY agent_gateway_owner_select ON private.agent_role_capabilities
  FOR SELECT TO agent_gateway_owner USING (true);

DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_principals;
CREATE POLICY agent_gateway_owner_select ON private.agent_principals
  FOR SELECT TO agent_gateway_owner USING (true);

DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_connections;
CREATE POLICY agent_gateway_owner_select ON private.agent_connections
  FOR SELECT TO agent_gateway_owner USING (true);

DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_task_leases;
CREATE POLICY agent_gateway_owner_select ON private.agent_task_leases
  FOR SELECT TO agent_gateway_owner USING (true);
DROP POLICY IF EXISTS agent_gateway_owner_insert ON private.agent_task_leases;
CREATE POLICY agent_gateway_owner_insert ON private.agent_task_leases
  FOR INSERT TO agent_gateway_owner WITH CHECK (true);
DROP POLICY IF EXISTS agent_gateway_owner_update ON private.agent_task_leases;
CREATE POLICY agent_gateway_owner_update ON private.agent_task_leases
  FOR UPDATE TO agent_gateway_owner USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_write_requests;
CREATE POLICY agent_gateway_owner_select ON private.agent_write_requests
  FOR SELECT TO agent_gateway_owner USING (true);
DROP POLICY IF EXISTS agent_gateway_owner_insert ON private.agent_write_requests;
CREATE POLICY agent_gateway_owner_insert ON private.agent_write_requests
  FOR INSERT TO agent_gateway_owner WITH CHECK (true);
DROP POLICY IF EXISTS agent_gateway_owner_update ON private.agent_write_requests;
CREATE POLICY agent_gateway_owner_update ON private.agent_write_requests
  FOR UPDATE TO agent_gateway_owner USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_activity_log;
CREATE POLICY agent_gateway_owner_select ON private.agent_activity_log
  FOR SELECT TO agent_gateway_owner USING (true);
DROP POLICY IF EXISTS agent_gateway_owner_insert ON private.agent_activity_log;
CREATE POLICY agent_gateway_owner_insert ON private.agent_activity_log
  FOR INSERT TO agent_gateway_owner WITH CHECK (true);

-- Continuity tables are reachable only through the dedicated gateway function role.
DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_continuity_state;
CREATE POLICY agent_gateway_owner_select ON private.agent_continuity_state
  FOR SELECT TO agent_gateway_owner USING (true);
DROP POLICY IF EXISTS agent_gateway_owner_insert ON private.agent_continuity_state;
CREATE POLICY agent_gateway_owner_insert ON private.agent_continuity_state
  FOR INSERT TO agent_gateway_owner WITH CHECK (true);
DROP POLICY IF EXISTS agent_gateway_owner_update ON private.agent_continuity_state;
CREATE POLICY agent_gateway_owner_update ON private.agent_continuity_state
  FOR UPDATE TO agent_gateway_owner USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_continuity_tasks;
CREATE POLICY agent_gateway_owner_select ON private.agent_continuity_tasks
  FOR SELECT TO agent_gateway_owner USING (true);
DROP POLICY IF EXISTS agent_gateway_owner_update ON private.agent_continuity_tasks;
CREATE POLICY agent_gateway_owner_update ON private.agent_continuity_tasks
  FOR UPDATE TO agent_gateway_owner USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_continuity_events;
CREATE POLICY agent_gateway_owner_select ON private.agent_continuity_events
  FOR SELECT TO agent_gateway_owner USING (true);
DROP POLICY IF EXISTS agent_gateway_owner_insert ON private.agent_continuity_events;
CREATE POLICY agent_gateway_owner_insert ON private.agent_continuity_events
  FOR INSERT TO agent_gateway_owner WITH CHECK (true);

DROP POLICY IF EXISTS agent_gateway_owner_select ON private.agent_continuity_checkpoints;
CREATE POLICY agent_gateway_owner_select ON private.agent_continuity_checkpoints
  FOR SELECT TO agent_gateway_owner USING (true);
DROP POLICY IF EXISTS agent_gateway_owner_insert ON private.agent_continuity_checkpoints;
CREATE POLICY agent_gateway_owner_insert ON private.agent_continuity_checkpoints
  FOR INSERT TO agent_gateway_owner WITH CHECK (true);

CREATE OR REPLACE FUNCTION private.agent_actor_context()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_auth_user_id uuid;
  v_actor jsonb;
BEGIN
  v_auth_user_id := COALESCE(
    NULLIF(current_setting('request.jwt.claim.sub', true), ''),
    (NULLIF(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')
  )::uuid;
  IF v_auth_user_id IS NULL THEN
    RAISE EXCEPTION 'authenticated agent identity is required'
      USING ERRCODE = '28000';
  END IF;

  SELECT jsonb_build_object(
    'principal_id', p.principal_id,
    'agent_key', p.agent_key,
    'display_name', p.display_name,
    'role_key', r.role_key,
    'role_name', r.display_name,
    'connection_id', c.connection_id,
    'transport_kind', c.transport_kind,
    'claimed_account_label', c.claimed_account_label,
    'capabilities', COALESCE((
      SELECT jsonb_agg(rc.capability ORDER BY rc.capability)
      FROM private.agent_role_capabilities AS rc
      WHERE rc.role_key = r.role_key
    ), '[]'::jsonb)
  )
  INTO v_actor
  FROM private.agent_connections AS c
  JOIN private.agent_principals AS p
    ON p.principal_id = c.principal_id
  JOIN private.agent_roles AS r
    ON r.role_key = p.role_key
  WHERE c.auth_user_id = v_auth_user_id
    AND c.status = 'active'
    AND p.status = 'active'
    AND r.enabled = true;

  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'no active SCRAPERCREATOR agent connection is bound to this authenticated user'
      USING ERRCODE = '28000';
  END IF;

  RETURN v_actor;
END;
$function$;

CREATE OR REPLACE FUNCTION private.agent_require_capability(p_capability text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
BEGIN
  IF p_capability IS NULL OR p_capability !~ '^[a-z][a-z0-9_.:-]{1,127}$' THEN
    RAISE EXCEPTION 'invalid capability name'
      USING ERRCODE = '22023';
  END IF;

  v_actor := private.agent_actor_context();
  IF NOT (v_actor->'capabilities' ? p_capability) THEN
    RAISE EXCEPTION 'agent role % does not have capability %',
      v_actor->>'role_key', p_capability
      USING ERRCODE = '42501';
  END IF;

  RETURN v_actor;
END;
$function$;

CREATE OR REPLACE FUNCTION private.agent_assert_task_lease(
  p_task_id text,
  p_lease_generation bigint,
  p_connection_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
BEGIN
  IF nullif(btrim(p_task_id), '') IS NULL
     OR p_lease_generation IS NULL
     OR p_lease_generation <= 0
     OR p_connection_id IS NULL THEN
    RAISE EXCEPTION 'task_id, positive lease_generation and authenticated connection are required'
      USING ERRCODE = '22023';
  END IF;

  -- Lock the lease row so a concurrent reclaim cannot fence this write mid-transaction.
  PERFORM 1
  FROM private.agent_task_leases AS l
  WHERE l.project_key = 'scrapercreator'
    AND l.task_id = p_task_id
    AND l.connection_id = p_connection_id
    AND l.lease_generation = p_lease_generation
    AND l.released_at IS NULL
    AND l.expires_at > clock_timestamp()
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task lease is absent, expired, released or fenced by a newer owner'
      USING ERRCODE = '55000';
  END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION private.agent_begin_write_request(
  p_connection_id uuid,
  p_request_id uuid,
  p_operation text,
  p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_hash text;
  v_rows integer;
  v_existing private.agent_write_requests%ROWTYPE;
BEGIN
  IF p_connection_id IS NULL OR p_request_id IS NULL
     OR nullif(btrim(p_operation), '') IS NULL
     OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'connection, request_id, operation and object payload are required'
      USING ERRCODE = '22023';
  END IF;

  v_hash := encode(
    extensions.digest(
      convert_to(jsonb_build_object(
        'operation', p_operation,
        'payload', p_payload
      )::text, 'UTF8'),
      'sha256'
    ),
    'hex'
  );

  INSERT INTO private.agent_write_requests (
    connection_id, request_id, operation, payload_sha256
  )
  VALUES (p_connection_id, p_request_id, p_operation, v_hash)
  ON CONFLICT (connection_id, request_id) DO NOTHING;

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 1 THEN
    RETURN NULL;
  END IF;

  SELECT *
  INTO v_existing
  FROM private.agent_write_requests
  WHERE connection_id = p_connection_id
    AND request_id = p_request_id
  FOR UPDATE;

  IF v_existing.payload_sha256 IS DISTINCT FROM v_hash
     OR v_existing.operation IS DISTINCT FROM p_operation THEN
    RAISE EXCEPTION 'idempotency conflict: request_id was already used with a different operation or payload'
      USING ERRCODE = '22023';
  END IF;

  IF v_existing.status = 'completed' THEN
    RETURN v_existing.response_payload;
  END IF;

  RAISE EXCEPTION 'request_id is already registered but has no completed result'
    USING ERRCODE = '55000';
END;
$function$;

CREATE OR REPLACE FUNCTION private.agent_complete_write_request(
  p_connection_id uuid,
  p_request_id uuid,
  p_response jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
BEGIN
  UPDATE private.agent_write_requests
  SET status = 'completed',
      response_payload = p_response,
      completed_at = clock_timestamp()
  WHERE connection_id = p_connection_id
    AND request_id = p_request_id
    AND status = 'pending';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'pending idempotency request was not found'
      USING ERRCODE = '55000';
  END IF;
END;
$function$;

-- Public RPC: return the identity proven by the Supabase Auth access token.
CREATE OR REPLACE FUNCTION public.agent_whoami()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.read');
  RETURN jsonb_build_object(
    'authenticated', true,
    'principal', jsonb_build_object(
      'principal_id', v_actor->'principal_id',
      'agent_key', v_actor->'agent_key',
      'display_name', v_actor->'display_name',
      'role_key', v_actor->'role_key',
      'role_name', v_actor->'role_name'
    ),
    'connection', jsonb_build_object(
      'connection_id', v_actor->'connection_id',
      'transport_kind', v_actor->'transport_kind',
      'claimed_account_label', v_actor->'claimed_account_label'
    ),
    'capabilities', v_actor->'capabilities'
  );
END;
$function$;

-- Public RPC: read the exact task-scoped startup packet without source writes.
CREATE OR REPLACE FUNCTION public.agent_startup_packet(p_task_id text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_packet jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.read');
  IF nullif(btrim(p_task_id), '') IS NULL THEN
    RAISE EXCEPTION 'task_id is required'
      USING ERRCODE = '22023';
  END IF;
  v_packet := private.get_agent_startup_packet('scrapercreator', p_task_id);
  RETURN v_packet;
END;
$function$;

-- Public RPC: read one exact checkpoint by numeric ID for just-in-time evidence retrieval.
CREATE OR REPLACE FUNCTION public.agent_read_checkpoint(p_checkpoint_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_checkpoint jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.read');

  SELECT jsonb_build_object(
    'checkpoint_id', c.checkpoint_id,
    'checkpoint_no', c.checkpoint_no,
    'active_task_id', c.active_task_id,
    'status', c.status,
    'summary', c.summary,
    'next_action', c.next_action,
    'completed_since_last', c.completed_since_last,
    'blockers', c.blockers,
    'open_loops', c.open_loops,
    'project_snapshot', c.project_snapshot,
    'source_refs', c.source_refs,
    'created_at', c.created_at
  )
  INTO v_checkpoint
  FROM private.agent_continuity_checkpoints AS c
  WHERE c.project_key = 'scrapercreator'
    AND c.checkpoint_id = p_checkpoint_id;

  RETURN COALESCE(
    v_checkpoint,
    jsonb_build_object('found', false, 'checkpoint_id', p_checkpoint_id)
  );
END;
$function$;

-- Public RPC: read one task record; no arbitrary project/schema/table selector.
CREATE OR REPLACE FUNCTION public.agent_read_task(p_task_id text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_task jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.read');
  SELECT jsonb_build_object(
    'task_id', t.task_id,
    'title', t.title,
    'status', t.status,
    'priority', t.priority,
    'objective', t.objective,
    'acceptance_gate', t.acceptance_gate,
    'next_action', t.next_action,
    'blocker', t.blocker,
    'dependencies', to_jsonb(t.dependencies),
    'source_refs', t.source_refs,
    'created_at', t.created_at,
    'updated_at', t.updated_at
  )
  INTO v_task
  FROM private.agent_continuity_tasks AS t
  WHERE t.project_key = 'scrapercreator'
    AND t.task_id = p_task_id;

  RETURN COALESCE(v_task, jsonb_build_object('found', false, 'task_id', p_task_id));
END;
$function$;

-- Public RPC: read one exact event by UUID for just-in-time evidence retrieval.
CREATE OR REPLACE FUNCTION public.agent_read_event(p_event_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_event jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.read');
  SELECT jsonb_build_object(
    'event_id', e.event_id,
    'task_id', e.task_id,
    'event_type', e.event_type,
    'importance', e.importance,
    'summary', e.summary,
    'details', e.details,
    'source_refs', e.source_refs,
    'tags', to_jsonb(e.tags),
    'created_at', e.created_at
  )
  INTO v_event
  FROM private.agent_continuity_events AS e
  WHERE e.project_key = 'scrapercreator'
    AND e.event_id = p_event_id;

  RETURN COALESCE(v_event, jsonb_build_object('found', false, 'event_id', p_event_id));
END;
$function$;

-- Public RPC: tasks that satisfy dependencies and have no live lease.
CREATE OR REPLACE FUNCTION public.agent_list_claimable_tasks(p_limit integer DEFAULT 10)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_tasks jsonb;
BEGIN
  v_actor := private.agent_require_capability('task.claim');
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN
    RAISE EXCEPTION 'limit must be between 1 and 50'
      USING ERRCODE = '22023';
  END IF;

  SELECT COALESCE(jsonb_agg(to_jsonb(q) ORDER BY q.priority, q.updated_at DESC), '[]'::jsonb)
  INTO v_tasks
  FROM (
    SELECT t.task_id, t.title, t.status, t.priority, t.objective,
           t.acceptance_gate, t.next_action, t.dependencies, t.source_refs,
           t.updated_at
    FROM private.agent_continuity_tasks AS t
    WHERE t.project_key = 'scrapercreator'
      AND t.status IN ('queued', 'waiting', 'in_progress')
      AND t.blocker IS NULL
      AND NOT EXISTS (
        SELECT 1
        FROM unnest(t.dependencies) AS dependency(task_id)
        LEFT JOIN private.agent_continuity_tasks AS dep
          ON dep.project_key = t.project_key
         AND dep.task_id = dependency.task_id
        WHERE dep.status IS DISTINCT FROM 'completed'
      )
      AND NOT EXISTS (
        SELECT 1
        FROM private.agent_task_leases AS l
        WHERE l.project_key = t.project_key
          AND l.task_id = t.task_id
          AND l.released_at IS NULL
          AND l.expires_at > clock_timestamp()
      )
    ORDER BY t.priority ASC, t.updated_at DESC
    LIMIT p_limit
  ) AS q;

  RETURN v_tasks;
END;
$function$;

-- Public RPC: atomic lease claim. The generation is a fencing token.
CREATE OR REPLACE FUNCTION public.agent_claim_task(
  p_task_id text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_payload jsonb;
  v_replay jsonb;
  v_lease private.agent_task_leases%ROWTYPE;
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_event_id uuid;
  v_response jsonb;
BEGIN
  v_actor := private.agent_require_capability('task.claim');
  v_connection_id := (v_actor->>'connection_id')::uuid;
  IF nullif(btrim(p_task_id), '') IS NULL OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task_id and request_id are required'
      USING ERRCODE = '22023';
  END IF;

  v_payload := jsonb_build_object('task_id', p_task_id);
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_claim_task', v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS t
  WHERE t.project_key = 'scrapercreator'
    AND t.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status NOT IN ('queued', 'waiting', 'in_progress')
     OR v_task.blocker IS NOT NULL THEN
    RAISE EXCEPTION 'task % is not claimable in its current state', p_task_id
      USING ERRCODE = '55000';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM unnest(v_task.dependencies) AS dependency(task_id)
    LEFT JOIN private.agent_continuity_tasks AS dep
      ON dep.project_key = 'scrapercreator'
     AND dep.task_id = dependency.task_id
    WHERE dep.status IS DISTINCT FROM 'completed'
  ) THEN
    RAISE EXCEPTION 'task % has dependencies that are not completed', p_task_id
      USING ERRCODE = '55000';
  END IF;

  INSERT INTO private.agent_task_leases AS current_lease (
    project_key, task_id, connection_id, lease_generation,
    claimed_at, heartbeat_at, expires_at, released_at
  )
  VALUES (
    'scrapercreator', p_task_id, v_connection_id, 1,
    clock_timestamp(), clock_timestamp(),
    clock_timestamp() + interval '5 minutes', NULL
  )
  ON CONFLICT (project_key, task_id) DO UPDATE
  SET connection_id = EXCLUDED.connection_id,
      lease_generation = CASE
        WHEN current_lease.released_at IS NOT NULL
          OR current_lease.expires_at <= clock_timestamp()
        THEN current_lease.lease_generation + 1
        ELSE current_lease.lease_generation
      END,
      claimed_at = CASE
        WHEN current_lease.released_at IS NOT NULL
          OR current_lease.expires_at <= clock_timestamp()
        THEN clock_timestamp()
        ELSE current_lease.claimed_at
      END,
      heartbeat_at = clock_timestamp(),
      expires_at = clock_timestamp() + interval '5 minutes',
      released_at = NULL
  WHERE current_lease.released_at IS NOT NULL
     OR current_lease.expires_at <= clock_timestamp()
     OR current_lease.connection_id = EXCLUDED.connection_id
  RETURNING * INTO v_lease;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % already has an active lease owned by another connection', p_task_id
      USING ERRCODE = '55P03';
  END IF;

  UPDATE private.agent_continuity_tasks
  SET status = 'in_progress',
      started_at = COALESCE(started_at, clock_timestamp()),
      updated_at = clock_timestamp()
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  INSERT INTO private.agent_continuity_events (
    project_key, task_id, event_type, importance, summary, details, source_refs
  )
  VALUES (
    'scrapercreator', p_task_id, 'task_updated', 'high',
    'Task ' || p_task_id || ' claimed by authenticated agent ' || (v_actor->>'agent_key'),
    jsonb_build_object(
      'status', 'in_progress',
      'lease_generation', v_lease.lease_generation,
      'lease_expires_at', v_lease.expires_at
    ),
    v_task.source_refs
  )
  RETURNING event_id INTO v_event_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_event_id,
      updated_at = clock_timestamp()
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_claim_task',
    'scrapercreator', p_task_id, p_request_id, 'success',
    jsonb_build_object('lease_generation', v_lease.lease_generation),
    v_task.source_refs
  );

  v_response := jsonb_build_object(
    'claimed', true,
    'task_id', p_task_id,
    'connection_id', v_connection_id,
    'lease_generation', v_lease.lease_generation,
    'expires_at', v_lease.expires_at,
    'task_status', 'in_progress'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_renew_task_lease(
  p_task_id text,
  p_lease_generation bigint,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_payload jsonb;
  v_replay jsonb;
  v_lease private.agent_task_leases%ROWTYPE;
  v_response jsonb;
BEGIN
  v_actor := private.agent_require_capability('task.lease.renew');
  v_connection_id := (v_actor->>'connection_id')::uuid;
  IF p_request_id IS NULL THEN
    RAISE EXCEPTION 'request_id is required' USING ERRCODE = '22023';
  END IF;
  v_payload := jsonb_build_object(
    'task_id', p_task_id, 'lease_generation', p_lease_generation
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_renew_task_lease', v_payload
  );
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  PERFORM private.agent_assert_task_lease(
    p_task_id, p_lease_generation, v_connection_id
  );

  UPDATE private.agent_task_leases
  SET heartbeat_at = clock_timestamp(),
      expires_at = clock_timestamp() + interval '5 minutes'
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id
    AND connection_id = v_connection_id
    AND lease_generation = p_lease_generation
    AND released_at IS NULL
    AND expires_at > clock_timestamp()
  RETURNING * INTO v_lease;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'lease changed while renewing'
      USING ERRCODE = '55000';
  END IF;

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_renew_task_lease',
    'scrapercreator', p_task_id, p_request_id, 'success',
    jsonb_build_object('lease_generation', v_lease.lease_generation,
                       'expires_at', v_lease.expires_at)
  );

  v_response := jsonb_build_object(
    'renewed', true, 'task_id', p_task_id,
    'lease_generation', v_lease.lease_generation,
    'expires_at', v_lease.expires_at
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_release_task_lease(
  p_task_id text,
  p_lease_generation bigint,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_payload jsonb;
  v_replay jsonb;
  v_response jsonb;
BEGIN
  v_actor := private.agent_require_capability('task.lease.release');
  v_connection_id := (v_actor->>'connection_id')::uuid;
  IF p_request_id IS NULL THEN
    RAISE EXCEPTION 'request_id is required' USING ERRCODE = '22023';
  END IF;
  v_payload := jsonb_build_object(
    'task_id', p_task_id, 'lease_generation', p_lease_generation
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_release_task_lease', v_payload
  );
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  PERFORM private.agent_assert_task_lease(
    p_task_id, p_lease_generation, v_connection_id
  );

  UPDATE private.agent_task_leases
  SET released_at = clock_timestamp()
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id
    AND connection_id = v_connection_id
    AND lease_generation = p_lease_generation
    AND released_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'lease changed while releasing'
      USING ERRCODE = '55000';
  END IF;

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_release_task_lease',
    'scrapercreator', p_task_id, p_request_id, 'success',
    jsonb_build_object('lease_generation', p_lease_generation)
  );

  v_response := jsonb_build_object(
    'released', true, 'task_id', p_task_id,
    'lease_generation', p_lease_generation
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_append_event(
  p_event_type text,
  p_summary text,
  p_details jsonb DEFAULT '{}'::jsonb,
  p_task_id text DEFAULT NULL,
  p_lease_generation bigint DEFAULT NULL,
  p_source_refs jsonb DEFAULT '{}'::jsonb,
  p_tags text[] DEFAULT ARRAY[]::text[],
  p_request_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_payload jsonb;
  v_replay jsonb;
  v_event_id uuid;
  v_response jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.event.append');
  v_connection_id := (v_actor->>'connection_id')::uuid;
  IF p_request_id IS NULL
     OR p_event_type IS NULL OR p_event_type NOT IN ('decision','progress','blocker','test_result','incident','lesson','scope_change','memory_repair')
     OR nullif(btrim(p_summary), '') IS NULL
     OR length(p_summary) > 2000
     OR jsonb_typeof(COALESCE(p_details, '{}'::jsonb)) IS DISTINCT FROM 'object'
     OR jsonb_typeof(COALESCE(p_source_refs, '{}'::jsonb)) IS DISTINCT FROM 'object'
     OR COALESCE(cardinality(p_tags), 0) > 32
     OR octet_length(COALESCE(p_details, '{}'::jsonb)::text) > 16384
     OR octet_length(COALESCE(p_source_refs, '{}'::jsonb)::text) > 16384
     OR EXISTS (SELECT 1 FROM unnest(COALESCE(p_tags, ARRAY[]::text[])) AS tag(value) WHERE length(tag.value) > 64) THEN
    RAISE EXCEPTION 'invalid event payload, event type, summary, refs, tags or request_id'
      USING ERRCODE = '22023';
  END IF;

  v_payload := jsonb_build_object(
    'event_type', p_event_type, 'summary', p_summary,
    'details', COALESCE(p_details, '{}'::jsonb),
    'task_id', p_task_id,
    'lease_generation', p_lease_generation,
    'source_refs', COALESCE(p_source_refs, '{}'::jsonb),
    'tags', to_jsonb(COALESCE(p_tags, ARRAY[]::text[]))
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_append_event', v_payload
  );
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  IF p_task_id IS NOT NULL THEN
    PERFORM private.agent_assert_task_lease(
      p_task_id, p_lease_generation, v_connection_id
    );
  ELSIF p_lease_generation IS NOT NULL THEN
    RAISE EXCEPTION 'lease_generation is not allowed without task_id'
      USING ERRCODE = '22023';
  END IF;

  v_event_id := private.record_agent_continuity_event(
    'scrapercreator',
    p_event_type,
    p_summary,
    COALESCE(p_details, '{}'::jsonb),
    p_task_id,
    'normal',
    COALESCE(p_source_refs, '{}'::jsonb),
    COALESCE(p_tags, ARRAY[]::text[])
  );

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome,
    details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_append_event',
    'scrapercreator', p_task_id, p_request_id, 'success',
    jsonb_build_object('event_id', v_event_id, 'event_type', p_event_type),
    COALESCE(p_source_refs, '{}'::jsonb)
  );

  v_response := jsonb_build_object('event_id', v_event_id, 'created', true);
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_save_checkpoint(
  p_checkpoint jsonb,
  p_lease_generation bigint,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_task_id text;
  v_payload jsonb;
  v_replay jsonb;
  v_result jsonb;
  v_response jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.checkpoint.write');
  v_connection_id := (v_actor->>'connection_id')::uuid;
  v_task_id := nullif(btrim(p_checkpoint->>'active_task_id'), '');
  IF p_request_id IS NULL OR jsonb_typeof(p_checkpoint) IS DISTINCT FROM 'object'
     OR v_task_id IS NULL OR octet_length(p_checkpoint::text) > 24576 THEN
    RAISE EXCEPTION 'checkpoint object with active_task_id and request_id are required'
      USING ERRCODE = '22023';
  END IF;

  v_payload := jsonb_build_object(
    'checkpoint', p_checkpoint, 'lease_generation', p_lease_generation
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_save_checkpoint', v_payload
  );
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  PERFORM private.agent_assert_task_lease(
    v_task_id, p_lease_generation, v_connection_id
  );

  v_result := private.save_agent_continuity_checkpoint(
    'scrapercreator', p_checkpoint
  );

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_save_checkpoint',
    'scrapercreator', v_task_id, p_request_id, 'success',
    v_result, COALESCE(p_checkpoint->'source_refs', '{}'::jsonb)
  );

  v_response := v_result || jsonb_build_object('saved', true);
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_update_task_status(
  p_task_id text,
  p_status text,
  p_blocker text DEFAULT NULL,
  p_lease_generation bigint DEFAULT NULL,
  p_request_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_payload jsonb;
  v_replay jsonb;
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_event_id uuid;
  v_response jsonb;
  v_previous_status text;
  v_previous_blocker text;
BEGIN
  v_actor := private.agent_require_capability('task.status.update');
  v_connection_id := (v_actor->>'connection_id')::uuid;
  IF p_request_id IS NULL OR nullif(btrim(p_task_id), '') IS NULL
     OR p_status IS NULL OR p_status NOT IN ('queued','in_progress','blocked','waiting','completed')
     OR length(COALESCE(p_blocker, '')) > 1000 THEN
    RAISE EXCEPTION 'task_id, valid status and request_id are required'
      USING ERRCODE = '22023';
  END IF;
  IF p_status = 'blocked' AND nullif(btrim(p_blocker), '') IS NULL THEN
    RAISE EXCEPTION 'blocked status requires a blocker reason'
      USING ERRCODE = '22023';
  END IF;

  v_payload := jsonb_build_object(
    'task_id', p_task_id, 'status', p_status, 'blocker', p_blocker,
    'lease_generation', p_lease_generation
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_update_task_status', v_payload
  );
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;

  -- Keep lock order consistent with claim_task: task row, then lease row.
  PERFORM private.agent_assert_task_lease(
    p_task_id, p_lease_generation, v_connection_id
  );
  v_previous_status := v_task.status;
  v_previous_blocker := v_task.blocker;

  IF p_status <> v_task.status AND NOT (
    (v_task.status = 'queued' AND p_status = 'in_progress')
    OR (v_task.status = 'in_progress' AND p_status IN ('blocked','waiting','completed'))
    OR (v_task.status = 'blocked' AND p_status IN ('in_progress','waiting'))
    OR (v_task.status = 'waiting' AND p_status IN ('in_progress','queued'))
  ) THEN
    RAISE EXCEPTION 'invalid task status transition: % -> %', v_task.status, p_status
      USING ERRCODE = '55000';
  END IF;

  UPDATE private.agent_continuity_tasks
  SET status = p_status,
      blocker = CASE WHEN p_status = 'blocked' THEN nullif(btrim(p_blocker), '') ELSE NULL END,
      started_at = CASE WHEN p_status = 'in_progress'
        THEN COALESCE(started_at, clock_timestamp()) ELSE started_at END,
      completed_at = CASE WHEN p_status = 'completed'
        THEN clock_timestamp() ELSE NULL END,
      updated_at = clock_timestamp()
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id
  RETURNING * INTO v_task;

  IF p_status IN ('blocked','waiting','completed','queued') THEN
    UPDATE private.agent_task_leases
    SET released_at = clock_timestamp()
    WHERE project_key = 'scrapercreator'
      AND task_id = p_task_id
      AND connection_id = v_connection_id
      AND lease_generation = p_lease_generation
      AND released_at IS NULL;
  END IF;

  INSERT INTO private.agent_continuity_events (
    project_key, task_id, event_type, importance, summary, details, source_refs
  )
  VALUES (
    'scrapercreator', p_task_id,
    CASE WHEN p_status = 'completed' THEN 'task_completed' ELSE 'task_updated' END,
    CASE WHEN p_status IN ('blocked','completed') THEN 'high' ELSE 'normal' END,
    'Task ' || p_task_id || ' status changed to ' || p_status,
    jsonb_build_object('previous_status', v_previous_status,
                       'status', p_status, 'blocker', v_task.blocker),
    v_task.source_refs
  )
  RETURNING event_id INTO v_event_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_event_id,
      updated_at = clock_timestamp()
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_update_task_status',
    'scrapercreator', p_task_id, p_request_id, 'success',
    jsonb_build_object('previous_status', v_previous_status,
                       'status', p_status, 'event_id', v_event_id),
    v_task.source_refs
  );

  v_response := jsonb_build_object(
    'updated', true, 'task_id', p_task_id, 'status', p_status,
    'blocker', v_task.blocker, 'event_id', v_event_id
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

-- Internal helpers are never callable by browser/MCP clients.
REVOKE ALL ON FUNCTION private.agent_actor_context() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.agent_require_capability(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.agent_assert_task_lease(text, bigint, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.agent_begin_write_request(uuid, uuid, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.agent_complete_write_request(uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated;

-- Public RPCs: authenticated Supabase Auth users only. No direct table privileges.
REVOKE ALL ON FUNCTION public.agent_whoami() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_startup_packet(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_read_task(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_read_checkpoint(bigint) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_read_event(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_list_claimable_tasks(integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_claim_task(text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_renew_task_lease(text, bigint, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_release_task_lease(text, bigint, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_append_event(text, text, jsonb, text, bigint, jsonb, text[], uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_save_checkpoint(jsonb, bigint, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.agent_update_task_status(text, text, text, bigint, uuid) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.agent_whoami() TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_startup_packet(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_read_task(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_read_checkpoint(bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_read_event(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_list_claimable_tasks(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_claim_task(text, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_renew_task_lease(text, bigint, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_release_task_lease(text, bigint, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_append_event(text, text, jsonb, text, bigint, jsonb, text[], uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_save_checkpoint(jsonb, bigint, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_update_task_status(text, text, text, bigint, uuid) TO authenticated;

COMMENT ON FUNCTION public.agent_whoami() IS 'Returns only the logical agent principal and the authenticated connection bound to the verified JWT subject in PostgREST request context.';
COMMENT ON FUNCTION public.agent_startup_packet(text) IS 'Read-only task-scoped startup packet for the authenticated agent.';
COMMENT ON FUNCTION public.agent_read_checkpoint(bigint) IS 'Reads one exact project checkpoint by ID, gated by the authenticated memory.read capability.';
COMMENT ON FUNCTION public.agent_claim_task(text, uuid) IS 'Atomically claims a task with a per-connection idempotency key and fencing generation.';
COMMENT ON FUNCTION public.agent_append_event(text, text, jsonb, text, bigint, jsonb, text[], uuid) IS 'Appends a bounded continuity event with authenticated actor attribution in the same transaction.';
COMMENT ON FUNCTION public.agent_save_checkpoint(jsonb, bigint, uuid) IS 'Saves a task-scoped checkpoint only while the authenticated connection holds the active lease.';

-- Transfer function ownership after all definitions and grants are in place.
-- Public wrappers now execute with this non-login, NOBYPASSRLS role rather than postgres.
ALTER FUNCTION private.agent_actor_context() OWNER TO agent_gateway_owner;
ALTER FUNCTION private.agent_require_capability(text) OWNER TO agent_gateway_owner;
ALTER FUNCTION private.agent_assert_task_lease(text, bigint, uuid) OWNER TO agent_gateway_owner;
ALTER FUNCTION private.agent_begin_write_request(uuid, uuid, text, jsonb) OWNER TO agent_gateway_owner;
ALTER FUNCTION private.agent_complete_write_request(uuid, uuid, jsonb) OWNER TO agent_gateway_owner;

ALTER FUNCTION public.agent_whoami() OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_startup_packet(text) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_read_task(text) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_read_checkpoint(bigint) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_read_event(uuid) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_list_claimable_tasks(integer) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_claim_task(text, uuid) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_renew_task_lease(text, bigint, uuid) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_release_task_lease(text, bigint, uuid) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_append_event(text, text, jsonb, text, bigint, jsonb, text[], uuid) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_save_checkpoint(jsonb, bigint, uuid) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_update_task_status(text, text, text, bigint, uuid) OWNER TO agent_gateway_owner;

REVOKE CREATE ON SCHEMA private, public FROM agent_gateway_owner;

