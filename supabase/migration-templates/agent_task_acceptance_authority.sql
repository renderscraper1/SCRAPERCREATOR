-- Reserve final task acceptance for the coordinator role.
-- Workers can report, append evidence and block work, but cannot approve their own output.

INSERT INTO private.agent_role_capabilities (role_key, capability)
VALUES ('coordinator', 'task.status.accept')
ON CONFLICT (role_key, capability) DO NOTHING;

-- Fail closed if this capability was manually attached to another role.
DELETE FROM private.agent_role_capabilities
WHERE capability = 'task.status.accept'
  AND role_key <> 'coordinator';

-- A submitted report is not an accepted result and must not unlock dependencies.
ALTER TABLE private.agent_continuity_tasks
  DROP CONSTRAINT IF EXISTS agent_continuity_tasks_status_check;
ALTER TABLE private.agent_continuity_tasks
  ADD CONSTRAINT agent_continuity_tasks_status_check
  CHECK (status = ANY (ARRAY['queued','in_progress','submitted','blocked','waiting','completed','cancelled']::text[]));

GRANT CREATE ON SCHEMA public TO agent_gateway_owner;
SET ROLE agent_gateway_owner;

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
BEGIN
  v_actor := private.agent_require_capability('task.status.update');
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF p_request_id IS NULL OR nullif(btrim(p_task_id), '') IS NULL
     OR p_status IS NULL OR p_status NOT IN ('queued','in_progress','submitted','blocked','waiting','completed')
     OR length(COALESCE(p_blocker, '')) > 1000 THEN
    RAISE EXCEPTION 'task_id, valid status and request_id are required'
      USING ERRCODE = '22023';
  END IF;

  IF p_status = 'blocked' AND nullif(btrim(p_blocker), '') IS NULL THEN
    RAISE EXCEPTION 'blocked status requires a blocker reason'
      USING ERRCODE = '22023';
  END IF;

  -- Only the coordinator may accept a submitted result.
  IF p_status = 'completed'
     AND NOT COALESCE(v_actor->'capabilities' ? 'task.status.accept', false) THEN
    RAISE EXCEPTION 'task completion requires coordinator acceptance'
      USING ERRCODE = '42501';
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

  v_previous_status := v_task.status;

  IF p_status = 'completed' THEN
    -- Acceptance is a coordinator review action, not a worker lease operation.
    -- It is legal only after a worker has explicitly submitted the result.
    IF v_task.status IS DISTINCT FROM 'submitted' THEN
      RAISE EXCEPTION 'only a submitted task can be accepted'
        USING ERRCODE = '55000';
    END IF;
  ELSE
    -- All worker execution transitions must be fenced by the active lease.
    PERFORM private.agent_assert_task_lease(
      p_task_id, p_lease_generation, v_connection_id
    );
  END IF;

  IF p_status <> v_task.status AND NOT (
    (v_task.status = 'queued' AND p_status = 'in_progress')
    OR (v_task.status = 'in_progress' AND p_status IN ('blocked','waiting','submitted'))
    OR (v_task.status = 'submitted' AND p_status = 'completed')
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

  IF p_status = 'completed' THEN
    -- A coordinator acceptance fences/releases any previous worker lease.
    UPDATE private.agent_task_leases
    SET released_at = clock_timestamp()
    WHERE project_key = 'scrapercreator'
      AND task_id = p_task_id
      AND released_at IS NULL;
  ELSIF p_status IN ('blocked','waiting','submitted','queued') THEN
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
    CASE WHEN p_status IN ('blocked','completed','submitted') THEN 'high' ELSE 'normal' END,
    'Task ' || p_task_id || ' status changed to ' || p_status,
    jsonb_build_object(
      'previous_status', v_previous_status,
      'status', p_status,
      'blocker', v_task.blocker,
      'accepted_by', CASE WHEN p_status = 'completed' THEN v_actor->>'agent_key' ELSE NULL END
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
    v_actor->>'transport_kind', 'agent_update_task_status',
    'scrapercreator', p_task_id, p_request_id, 'success',
    jsonb_build_object(
      'previous_status', v_previous_status,
      'status', p_status,
      'event_id', v_event_id,
      'accepted_by', CASE WHEN p_status = 'completed' THEN v_actor->>'agent_key' ELSE NULL END
    ),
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

COMMENT ON FUNCTION public.agent_update_task_status(text, text, text, bigint, uuid) IS
  'Workers transition in_progress to submitted under their active lease. Only the coordinator with task.status.accept can transition submitted to completed; acceptance does not require a worker lease.';

COMMENT ON FUNCTION public.agent_read_task(text) IS
  'Project-wide shared-memory read gated by memory.read. assigned_agent_key limits task discovery and claim, not confidentiality.';

COMMENT ON FUNCTION public.agent_read_event(uuid) IS
  'Project-wide shared-memory read gated by memory.read; events are intentionally visible to authorized project agents.';

COMMENT ON FUNCTION public.agent_read_checkpoint(bigint) IS
  'Project-wide shared-memory read gated by memory.read; checkpoints are intentionally visible to authorized project agents.';

RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM agent_gateway_owner;
