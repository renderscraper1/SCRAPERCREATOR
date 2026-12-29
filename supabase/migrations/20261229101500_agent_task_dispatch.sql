-- Minimal atomic coordinator-only task dispatch for SCRAPERCREATOR.
-- Source migration only: do not apply to the live Bridge until reviewed and approved.

INSERT INTO private.agent_role_capabilities(role_key, capability)
VALUES ('coordinator', 'task.dispatch')
ON CONFLICT (role_key, capability) DO NOTHING;

DELETE FROM private.agent_role_capabilities
WHERE capability = 'task.dispatch'
  AND role_key <> 'coordinator';

-- The gateway role is a NOLOGIN SECURITY DEFINER owner, not the table owner.
-- Keep its INSERT allowance narrower than the existing SELECT/UPDATE policies:
-- only new queued, assigned tasks with explicit dispatch provenance may be inserted.
DROP POLICY IF EXISTS agent_gateway_owner_dispatch_insert
  ON private.agent_continuity_tasks;
CREATE POLICY agent_gateway_owner_dispatch_insert
  ON private.agent_continuity_tasks
  FOR INSERT
  TO agent_gateway_owner
  WITH CHECK (
    project_key = 'scrapercreator'
    AND status = 'queued'
    AND assigned_agent_key IS NOT NULL
    AND blocker IS NULL
    AND source_refs ? 'dispatched_by'
    AND source_refs ? 'dispatch_request_id'
  );

GRANT USAGE ON SCHEMA private, public TO agent_gateway_owner;
GRANT CREATE ON SCHEMA public TO agent_gateway_owner;

SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION public.agent_list_dispatch_targets()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
  v_targets jsonb;
BEGIN
  v_actor := private.agent_require_capability('task.dispatch');
  IF v_actor->>'role_key' IS DISTINCT FROM 'coordinator' THEN
    RAISE EXCEPTION 'only the coordinator role may list dispatch targets'
      USING ERRCODE = '42501';
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'agent_key', p.agent_key,
        'display_name', p.display_name,
        'role_key', r.role_key,
        'active_connections', connection_count.count
      )
      ORDER BY r.display_name, p.display_name, p.agent_key
    ),
    '[]'::jsonb
  )
  INTO v_targets
  FROM private.agent_principals AS p
  JOIN private.agent_roles AS r
    ON r.role_key = p.role_key
  JOIN LATERAL (
    SELECT count(*)::integer AS count
    FROM private.agent_connections AS c
    WHERE c.principal_id = p.principal_id
      AND c.status = 'active'
  ) AS connection_count ON connection_count.count > 0
  WHERE p.status = 'active'
    AND r.enabled = true
    AND EXISTS (
      SELECT 1
      FROM private.agent_role_capabilities AS cap
      WHERE cap.role_key = r.role_key
        AND cap.capability = 'task.claim'
    );

  RETURN jsonb_build_object(
    'targets', v_targets,
    'count', jsonb_array_length(v_targets)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_dispatch_tasks(
  p_tasks jsonb,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_replay jsonb;
  v_payload jsonb;
  v_item jsonb;
  v_dependency jsonb;
  v_task_id text;
  v_event_id uuid;
  v_response jsonb;
  v_results jsonb := '[]'::jsonb;
  v_task_ids text[] := ARRAY[]::text[];
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_has_cycle boolean := false;
  v_task_count integer;
BEGIN
  v_actor := private.agent_require_capability('task.dispatch');
  IF v_actor->>'role_key' IS DISTINCT FROM 'coordinator' THEN
    RAISE EXCEPTION 'only the coordinator role may dispatch tasks'
      USING ERRCODE = '42501';
  END IF;
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF p_request_id IS NULL
     OR jsonb_typeof(p_tasks) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'request_id and a JSON array of tasks are required'
      USING ERRCODE = '22023';
  END IF;

  v_task_count := jsonb_array_length(p_tasks);
  IF v_task_count < 1 OR v_task_count > 25 THEN
    RAISE EXCEPTION 'a dispatch batch must contain between 1 and 25 tasks'
      USING ERRCODE = '22023';
  END IF;

  v_payload := jsonb_build_object('tasks', p_tasks);
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_dispatch_tasks', v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  -- Validate the entire batch before inserting any task.
  FOR v_item IN
    SELECT value
    FROM jsonb_array_elements(p_tasks) AS item(value)
  LOOP
    IF jsonb_typeof(v_item) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'every dispatch item must be a JSON object'
        USING ERRCODE = '22023';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM jsonb_object_keys(v_item) AS item_key(key)
      WHERE key NOT IN (
        'task_id', 'title', 'priority', 'objective', 'acceptance_gate',
        'next_action', 'assigned_agent_key', 'dependencies', 'source_refs',
        'metadata'
      )
    ) THEN
      RAISE EXCEPTION 'dispatch item contains unsupported fields'
        USING ERRCODE = '22023';
    END IF;

    IF jsonb_typeof(v_item->'task_id') IS DISTINCT FROM 'string'
       OR nullif(btrim(v_item->>'task_id'), '') IS NULL
       OR length(btrim(v_item->>'task_id')) > 128
       OR jsonb_typeof(v_item->'title') IS DISTINCT FROM 'string'
       OR nullif(btrim(v_item->>'title'), '') IS NULL
       OR length(btrim(v_item->>'title')) > 500
       OR jsonb_typeof(v_item->'priority') IS DISTINCT FROM 'number'
       OR (v_item->>'priority') !~ '^[1-5]$'
       OR jsonb_typeof(v_item->'assigned_agent_key') IS DISTINCT FROM 'string'
       OR nullif(btrim(v_item->>'assigned_agent_key'), '') IS NULL
       OR length(btrim(v_item->>'assigned_agent_key')) > 128 THEN
      RAISE EXCEPTION 'task_id, title, priority and assigned_agent_key are required and must be valid'
        USING ERRCODE = '22023';
    END IF;

    IF length(COALESCE(v_item->>'objective', '')) > 20000
       OR length(COALESCE(v_item->>'acceptance_gate', '')) > 20000
       OR length(COALESCE(v_item->>'next_action', '')) > 4000 THEN
      RAISE EXCEPTION 'objective, acceptance_gate or next_action exceeds its length limit'
        USING ERRCODE = '22023';
    END IF;

    IF (v_item ? 'dependencies'
        AND jsonb_typeof(v_item->'dependencies') IS DISTINCT FROM 'array')
       OR (v_item ? 'source_refs'
        AND jsonb_typeof(v_item->'source_refs') IS DISTINCT FROM 'object')
       OR (v_item ? 'metadata'
        AND jsonb_typeof(v_item->'metadata') IS DISTINCT FROM 'object') THEN
      RAISE EXCEPTION 'dependencies must be an array; source_refs and metadata must be objects'
        USING ERRCODE = '22023';
    END IF;

    IF jsonb_array_length(COALESCE(v_item->'dependencies', '[]'::jsonb)) > 25 THEN
      RAISE EXCEPTION 'a task may declare at most 25 dependencies'
        USING ERRCODE = '22023';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(COALESCE(v_item->'dependencies', '[]'::jsonb)) AS dep(value)
      WHERE jsonb_typeof(dep.value) IS DISTINCT FROM 'string'
         OR nullif(btrim(dep.value #>> '{}'), '') IS NULL
         OR length(dep.value #>> '{}') > 128
         OR dep.value #>> '{}' = btrim(v_item->>'task_id')
    ) THEN
      RAISE EXCEPTION 'dependencies must be non-empty task IDs and may not reference the task itself'
        USING ERRCODE = '22023';
    END IF;

    IF (
      SELECT count(*) <> count(DISTINCT dep.value #>> '{}')
      FROM jsonb_array_elements(COALESCE(v_item->'dependencies', '[]'::jsonb)) AS dep(value)
    ) THEN
      RAISE EXCEPTION 'duplicate dependencies are not allowed'
        USING ERRCODE = '22023';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM private.agent_principals AS p
      JOIN private.agent_roles AS r ON r.role_key = p.role_key
      WHERE p.agent_key = btrim(v_item->>'assigned_agent_key')
        AND p.status = 'active'
        AND r.enabled = true
        AND EXISTS (
          SELECT 1
          FROM private.agent_role_capabilities AS cap
          WHERE cap.role_key = r.role_key
            AND cap.capability = 'task.claim'
        )
        AND EXISTS (
          SELECT 1
          FROM private.agent_connections AS c
          WHERE c.principal_id = p.principal_id
            AND c.status = 'active'
        )
    ) THEN
      RAISE EXCEPTION 'assignee % is not an active task.claim agent with an active connection',
        btrim(v_item->>'assigned_agent_key')
        USING ERRCODE = '42501';
    END IF;
  END LOOP;

  IF (
    SELECT count(*) <> count(DISTINCT value->>'task_id')
    FROM jsonb_array_elements(p_tasks) AS item(value)
  ) THEN
    RAISE EXCEPTION 'task_id values must be unique within a dispatch batch'
      USING ERRCODE = '22023';
  END IF;

  SELECT array_agg(value->>'task_id')
  INTO v_task_ids
  FROM jsonb_array_elements(p_tasks) AS item(value);

  IF EXISTS (
    SELECT 1
    FROM private.agent_continuity_tasks AS existing
    WHERE existing.project_key = 'scrapercreator'
      AND existing.task_id = ANY(v_task_ids)
  ) THEN
    RAISE EXCEPTION 'one or more task IDs already exist'
      USING ERRCODE = '23505';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_tasks) AS item(value)
    CROSS JOIN LATERAL jsonb_array_elements_text(
      COALESCE(item.value->'dependencies', '[]'::jsonb)
    ) AS dep(task_id)
    WHERE NOT (dep.task_id = ANY(v_task_ids))
      AND NOT EXISTS (
        SELECT 1
        FROM private.agent_continuity_tasks AS existing
        WHERE existing.project_key = 'scrapercreator'
          AND existing.task_id = dep.task_id
      )
  ) THEN
    RAISE EXCEPTION 'every dependency must reference an existing task or another task in this batch'
      USING ERRCODE = '22023';
  END IF;

  -- Do not complete an old dangling dependency by introducing a new ID;
  -- it could create a cycle that cannot be detected from the new batch alone.
  IF EXISTS (
    SELECT 1
    FROM private.agent_continuity_tasks AS existing
    WHERE existing.project_key = 'scrapercreator'
      AND existing.dependencies && v_task_ids
  ) THEN
    RAISE EXCEPTION 'a pre-existing task already references one of the new task IDs; resolve that dependency separately'
      USING ERRCODE = '55000';
  END IF;

  WITH RECURSIVE batch_edges AS (
    SELECT
      item.value->>'task_id' AS task_id,
      dep.task_id AS dependency
    FROM jsonb_array_elements(p_tasks) AS item(value)
    CROSS JOIN LATERAL jsonb_array_elements_text(
      COALESCE(item.value->'dependencies', '[]'::jsonb)
    ) AS dep(task_id)
    WHERE dep.task_id = ANY(v_task_ids)
  ),
  walk(origin, node, path, cycle) AS (
    SELECT
      edge.task_id,
      edge.dependency,
      ARRAY[edge.task_id, edge.dependency]::text[],
      edge.task_id = edge.dependency
    FROM batch_edges AS edge
    UNION ALL
    SELECT
      walk.origin,
      edge.dependency,
      walk.path || edge.dependency,
      edge.dependency = ANY(walk.path)
    FROM walk
    JOIN batch_edges AS edge ON edge.task_id = walk.node
    WHERE NOT walk.cycle
  )
  SELECT EXISTS (SELECT 1 FROM walk WHERE cycle)
  INTO v_has_cycle;

  IF v_has_cycle THEN
    RAISE EXCEPTION 'dispatch dependencies contain a cycle'
      USING ERRCODE = '22023';
  END IF;

  -- All validations have passed. Insert the whole batch in this transaction.
  FOR v_item IN
    SELECT value
    FROM jsonb_array_elements(p_tasks) AS item(value)
  LOOP
    v_task_id := btrim(v_item->>'task_id');

    INSERT INTO private.agent_continuity_tasks (
      project_key,
      task_id,
      title,
      status,
      priority,
      objective,
      acceptance_gate,
      next_action,
      dependencies,
      source_refs,
      metadata,
      assigned_agent_key
    )
    VALUES (
      'scrapercreator',
      v_task_id,
      btrim(v_item->>'title'),
      'queued',
      (v_item->>'priority')::smallint,
      COALESCE(v_item->>'objective', ''),
      COALESCE(v_item->>'acceptance_gate', ''),
      COALESCE(v_item->>'next_action', ''),
      ARRAY(
        SELECT jsonb_array_elements_text(
          COALESCE(v_item->'dependencies', '[]'::jsonb)
        )
      ),
      COALESCE(NULLIF(v_item->'source_refs', 'null'::jsonb), '{}'::jsonb)
        || jsonb_build_object(
          'dispatched_by', v_actor->>'agent_key',
          'dispatch_request_id', p_request_id
        ),
      COALESCE(NULLIF(v_item->'metadata', 'null'::jsonb), '{}'::jsonb),
      btrim(v_item->>'assigned_agent_key')
    )
    RETURNING * INTO v_task;

    INSERT INTO private.agent_continuity_events (
      project_key, task_id, event_type, importance, summary, details, source_refs
    )
    VALUES (
      'scrapercreator',
      v_task_id,
      'task_created',
      'high',
      'Task ' || v_task_id || ' dispatched by coordinator ' || (v_actor->>'agent_key'),
      jsonb_build_object(
        'status', 'queued',
        'priority', v_task.priority,
        'assigned_agent_key', v_task.assigned_agent_key,
        'dependencies', to_jsonb(v_task.dependencies),
        'dispatch_request_id', p_request_id,
        'dispatched_by', v_actor->>'agent_key'
      ),
      v_task.source_refs
    )
    RETURNING event_id INTO v_event_id;

    UPDATE private.agent_continuity_state
    SET last_event_id = v_event_id,
        updated_at = clock_timestamp()
    WHERE project_key = 'scrapercreator';

    v_results := v_results || jsonb_build_array(
      jsonb_build_object(
        'task_id', v_task.task_id,
        'title', v_task.title,
        'status', v_task.status,
        'priority', v_task.priority,
        'assigned_agent_key', v_task.assigned_agent_key,
        'dependencies', to_jsonb(v_task.dependencies),
        'event_id', v_event_id
      )
    );
  END LOOP;

  -- One request_id maps to one immutable audit row per connection.
  -- Per-task provenance remains in each task_created event and the batch payload.
  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_dispatch_tasks',
    'scrapercreator',
    NULL,
    p_request_id,
    'success',
    jsonb_build_object(
      'task_count', v_task_count,
      'tasks', v_results
    ),
    jsonb_build_object(
      'dispatched_by', v_actor->>'agent_key',
      'dispatch_request_id', p_request_id,
      'task_ids', to_jsonb(v_task_ids)
    )
  );

  v_response := jsonb_build_object(
    'dispatched', true,
    'request_id', p_request_id,
    'task_count', v_task_count,
    'tasks', v_results
  );

  PERFORM private.agent_complete_write_request(
    v_connection_id, p_request_id, v_response
  );
  RETURN v_response;
END;
$function$;

COMMENT ON FUNCTION public.agent_list_dispatch_targets() IS
  'Coordinator-only list of active SCRAPERCREATOR principals with task.claim and an active connection.';
COMMENT ON FUNCTION public.agent_dispatch_tasks(jsonb, uuid) IS
  'Atomic coordinator-only dispatch of 1-25 new tasks. Validates assignees, dependencies, acyclic batch graph and idempotency before writing tasks, task_created events and attributed activity rows.';

REVOKE ALL ON FUNCTION public.agent_list_dispatch_targets() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.agent_dispatch_tasks(jsonb, uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION public.agent_list_dispatch_targets() TO authenticated;
GRANT EXECUTE ON FUNCTION public.agent_dispatch_tasks(jsonb, uuid) TO authenticated;

RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM agent_gateway_owner;
