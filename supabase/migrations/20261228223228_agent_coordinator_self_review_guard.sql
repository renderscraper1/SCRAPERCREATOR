-- Incremental deployment of the coordinator self-review safeguard.
-- The original 20261228114448 migration is already recorded in the live Bridge sandbox.
-- Do not replay or edit that applied version; this migration replaces only the review RPC.
-- The current function owner is agent_gateway_owner. Grant CREATE on public only
-- for the duration of the replacement, then remove it in the same transaction.

GRANT CREATE ON SCHEMA public TO agent_gateway_owner;
SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION public.agent_review_submitted_task(
  p_task_id text,
  p_report_batch_id uuid,
  p_decision text,
  p_reason text,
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
  v_payload jsonb;
  v_replay jsonb;
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_batch jsonb;
  v_submit record;
  v_latest_batch_id text;
  v_submitter_agent_key text;
  v_submitter_principal_id uuid;
  v_event_id uuid;
  v_now timestamptz;
  v_reason text;
  v_response jsonb;
  v_new_status text;
BEGIN
  v_actor := private.agent_require_capability('task.review.decide');
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF nullif(btrim(p_task_id), '') IS NULL
     OR p_report_batch_id IS NULL
     OR p_decision IS NULL
     OR p_decision NOT IN ('accept', 'return_for_revision')
     OR p_request_id IS NULL
     OR length(COALESCE(p_reason, '')) > 1500 THEN
    RAISE EXCEPTION 'task, batch, decision, request_id and valid reason are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := nullif(btrim(p_reason), '');
  IF p_decision = 'return_for_revision' AND v_reason IS NULL THEN
    RAISE EXCEPTION 'return_for_revision requires a non-empty reason'
      USING ERRCODE = '22023';
  END IF;

  IF p_decision = 'accept' THEN
    PERFORM private.agent_require_capability('task.status.accept');
  END IF;

  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'decision', p_decision,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_review_submitted_task', v_payload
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

  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can be reviewed'
      USING ERRCODE = '55000';
  END IF;

  SELECT
    l.principal_id,
    l.connection_id,
    l.created_at,
    l.details->>'event_id' AS status_event_id,
    p.agent_key,
    p.status AS principal_status,
    p.principal_id AS submitter_principal_id,
    EXISTS (
      SELECT 1
      FROM private.agent_connections AS c
      WHERE c.principal_id = p.principal_id
        AND c.status = 'active'
    ) AS has_active_connection
  INTO v_submit
  FROM private.agent_activity_log AS l
  JOIN private.agent_principals AS p
    ON p.principal_id = l.principal_id
  WHERE l.project_key = 'scrapercreator'
    AND l.task_id = p_task_id
    AND l.action = 'agent_update_task_status'
    AND l.outcome = 'success'
    AND l.details->>'status' = 'submitted'
  ORDER BY l.created_at DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'verified submitter activity was not found'
      USING ERRCODE = '55000';
  END IF;

  IF v_task.assigned_agent_key IS NOT NULL
     AND v_task.assigned_agent_key IS DISTINCT FROM v_submit.agent_key THEN
    RAISE EXCEPTION 'latest submitter does not match the task assignee'
      USING ERRCODE = '42501';
  END IF;

  -- A coordinator must not accept or return a submission made by the same principal.
  IF (v_actor->>'principal_id')::uuid
       IS NOT DISTINCT FROM v_submit.submitter_principal_id THEN
    RAISE EXCEPTION 'reviewer and submitter must be different principals'
      USING ERRCODE = '42501';
  END IF;

  SELECT e.details->>'report_batch_id'
    INTO v_latest_batch_id
  FROM private.agent_continuity_events AS e
  WHERE e.project_key = 'scrapercreator'
    AND e.task_id = p_task_id
    AND e.tags @> ARRAY['report_chunk']::text[]
    AND e.details->>'report_batch_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    AND e.created_at <= v_submit.created_at
  ORDER BY e.created_at DESC
  LIMIT 1;

  IF v_latest_batch_id IS NULL
     OR v_latest_batch_id IS DISTINCT FROM p_report_batch_id::text THEN
    RAISE EXCEPTION 'only the latest report batch for the current submission can be reviewed'
      USING ERRCODE = '55000';
  END IF;

  v_batch := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_batch->>'found' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'complete report batch is required before review'
      USING ERRCODE = '55000';
  END IF;

  v_now := clock_timestamp();
  v_submitter_agent_key := v_submit.agent_key;
  v_submitter_principal_id := v_submit.submitter_principal_id;

  IF p_decision = 'accept' THEN
    v_new_status := 'completed';

    UPDATE private.agent_continuity_tasks
    SET status = 'completed',
        blocker = NULL,
        completed_at = v_now,
        updated_at = v_now,
        metadata = metadata || jsonb_build_object(
          'accepted_batch_id', p_report_batch_id,
          'accepted_report_sha256', v_batch->>'sha256',
          'review', jsonb_build_object(
            'decision', 'accepted',
            'report_batch_id', p_report_batch_id,
            'report_sha256', v_batch->>'sha256',
            'integrity_level', v_batch->>'integrity_level',
            'reviewer_agent_key', v_actor->>'agent_key',
            'reviewer_principal_id', v_actor->>'principal_id',
            'reviewer_connection_id', v_connection_id,
            'submitter_agent_key', v_submitter_agent_key,
            'reviewed_at', v_now,
            'reason', v_reason
          )
        )
    WHERE project_key = 'scrapercreator'
      AND task_id = p_task_id;

    UPDATE private.agent_task_leases
    SET released_at = v_now
    WHERE project_key = 'scrapercreator'
      AND task_id = p_task_id
      AND released_at IS NULL;
  ELSE
    IF v_submit.principal_status IS DISTINCT FROM 'active'
       OR NOT v_submit.has_active_connection THEN
      RAISE EXCEPTION 'submitter identity has no active connection; refusing to reassign the task'
        USING ERRCODE = '55000';
    END IF;

    v_new_status := 'queued';

    UPDATE private.agent_continuity_tasks
    SET status = 'queued',
        blocker = NULL,
        completed_at = NULL,
        assigned_agent_key = v_submitter_agent_key,
        next_action = 'Corregir la entrega devuelta por revisión. Motivo: ' || left(v_reason, 1200),
        updated_at = v_now,
        metadata = metadata || jsonb_build_object(
          'review', jsonb_build_object(
            'decision', 'returned_for_revision',
            'report_batch_id', p_report_batch_id,
            'report_sha256', v_batch->>'sha256',
            'integrity_level', v_batch->>'integrity_level',
            'reviewer_agent_key', v_actor->>'agent_key',
            'reviewer_principal_id', v_actor->>'principal_id',
            'reviewer_connection_id', v_connection_id,
            'submitter_agent_key', v_submitter_agent_key,
            'submitter_principal_id', v_submitter_principal_id,
            'reviewed_at', v_now,
            'reason', v_reason
          )
        )
    WHERE project_key = 'scrapercreator'
      AND task_id = p_task_id;
  END IF;

  INSERT INTO private.agent_continuity_events (
    project_key, task_id, event_type, importance, summary, details, source_refs
  )
  VALUES (
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    CASE
      WHEN p_decision = 'accept'
      THEN 'Coordinator accepted report batch for task ' || p_task_id
      ELSE 'Coordinator returned task ' || p_task_id || ' for revision'
    END,
    jsonb_build_object(
      'decision', p_decision,
      'reason', v_reason,
      'previous_status', 'submitted',
      'status', v_new_status,
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_batch->>'sha256',
      'integrity_level', v_batch->>'integrity_level',
      'submitter_agent_key', v_submitter_agent_key,
      'submitter_principal_id', v_submitter_principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'reviewed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'reviewed_batch_id', p_report_batch_id,
      'reviewed_report_sha256', v_batch->>'sha256'
    )
  )
  RETURNING event_id INTO v_event_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id,
    connection_id,
    transport_kind,
    action,
    project_key,
    task_id,
    request_id,
    outcome,
    details,
    source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_review_submitted_task',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    jsonb_build_object(
      'decision', p_decision,
      'reason', v_reason,
      'status', v_new_status,
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_batch->>'sha256',
      'integrity_level', v_batch->>'integrity_level',
      'submitter_agent_key', v_submitter_agent_key,
      'event_id', v_event_id
    ),
    v_task.source_refs || jsonb_build_object('report_batch_id', p_report_batch_id)
  );

  v_response := jsonb_build_object(
    'reviewed', true,
    'task_id', p_task_id,
    'decision', p_decision,
    'status', v_new_status,
    'report_batch_id', p_report_batch_id,
    'report_sha256', v_batch->>'sha256',
    'integrity_level', v_batch->>'integrity_level',
    'submitter_agent_key', v_submitter_agent_key,
    'reviewer_agent_key', v_actor->>'agent_key',
    'event_id', v_event_id
  );

  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM agent_gateway_owner;
