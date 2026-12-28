-- Bind the two human validation tasks to their intended SCRAPERCREATOR principals.
-- Other tasks remain unassigned and keep the existing shared-worker behavior.
-- Enforce the assignment in both task discovery and the claim RPC; never rely on UI filtering alone.

ALTER TABLE private.agent_continuity_tasks
  ADD COLUMN IF NOT EXISTS assigned_agent_key text;

DO $constraint$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'agent_continuity_tasks_assigned_agent_key_fkey'
      AND conrelid = 'private.agent_continuity_tasks'::regclass
  ) THEN
    ALTER TABLE private.agent_continuity_tasks
      ADD CONSTRAINT agent_continuity_tasks_assigned_agent_key_fkey
      FOREIGN KEY (assigned_agent_key)
      REFERENCES private.agent_principals(agent_key)
      ON UPDATE CASCADE
      ON DELETE RESTRICT;
  END IF;
END;
$constraint$;

CREATE INDEX IF NOT EXISTS agent_continuity_tasks_assignee_idx
  ON private.agent_continuity_tasks (project_key, assigned_agent_key, status, priority)
  WHERE assigned_agent_key IS NOT NULL;

UPDATE private.agent_continuity_tasks
SET assigned_agent_key = CASE task_id
  WHEN 'SC-FREE-REAL-OPERATOR-A' THEN 'operador_a'
  WHEN 'SC-FREE-REAL-OPERATOR-B' THEN 'operador_b'
  ELSE assigned_agent_key
END,
updated_at = clock_timestamp()
WHERE project_key = 'scrapercreator'
  AND task_id IN ('SC-FREE-REAL-OPERATOR-A', 'SC-FREE-REAL-OPERATOR-B')
  AND assigned_agent_key IS DISTINCT FROM CASE task_id
    WHEN 'SC-FREE-REAL-OPERATOR-A' THEN 'operador_a'
    WHEN 'SC-FREE-REAL-OPERATOR-B' THEN 'operador_b'
  END;

COMMENT ON COLUMN private.agent_continuity_tasks.assigned_agent_key IS
  'Routing and claim ownership only. NULL remains claimable by any eligible agent; non-NULL is enforced by list and claim RPCs. It is not a confidentiality boundary: project memory is shared with principals holding memory.read.';

-- Temporary and transaction-scoped: restore the original public-schema ACL before commit.
GRANT CREATE ON SCHEMA public TO agent_gateway_owner;
SET LOCAL ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION public.agent_list_claimable_tasks(p_limit integer DEFAULT 10)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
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
           t.assigned_agent_key, t.updated_at
    FROM private.agent_continuity_tasks AS t
    WHERE t.project_key = 'scrapercreator'
      AND t.status IN ('queued', 'waiting', 'in_progress')
      AND t.blocker IS NULL
      AND (t.assigned_agent_key IS NULL OR t.assigned_agent_key = v_actor->>'agent_key')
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

CREATE OR REPLACE FUNCTION public.agent_claim_task(p_task_id text, p_request_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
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

  IF v_task.assigned_agent_key IS NOT NULL
     AND v_task.assigned_agent_key IS DISTINCT FROM v_actor->>'agent_key' THEN
    RAISE EXCEPTION 'task % is assigned to another agent', p_task_id
      USING ERRCODE = '42501';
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

CREATE OR REPLACE FUNCTION public.agent_read_task(p_task_id text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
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
    'assigned_agent_key', t.assigned_agent_key,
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


CREATE OR REPLACE FUNCTION public.agent_read_checkpoint(p_checkpoint_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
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

REVOKE ALL ON FUNCTION public.agent_list_claimable_tasks(integer)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.agent_list_claimable_tasks(integer)
  TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.agent_claim_task(text, uuid)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.agent_claim_task(text, uuid)
  TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.agent_read_task(text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.agent_read_task(text)
  TO authenticated, service_role;


REVOKE ALL ON FUNCTION public.agent_read_checkpoint(bigint)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.agent_read_checkpoint(bigint)
  TO authenticated, service_role;

RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM agent_gateway_owner;
