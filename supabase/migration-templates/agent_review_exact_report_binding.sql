-- SCRAPERCREATOR WP-01 / WP-02 candidate migration.
-- Replace exact report-review binding and establish task-before-lease lock order.
-- Apply only through a reviewed migration to an isolated Bridge sandbox.
-- This migration deliberately preserves existing function owners and ACLs.
-- It does not change service_role table privileges or claim post-commit immutability.

GRANT CREATE ON SCHEMA public, private TO agent_gateway_owner;
SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION private.agent_assert_task_lease(
  p_task_id text, p_lease_generation bigint, p_connection_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
BEGIN
  IF nullif(btrim(p_task_id), '') IS NULL
     OR p_lease_generation IS NULL
     OR p_lease_generation <= 0
     OR p_connection_id IS NULL THEN
    RAISE EXCEPTION 'task_id, positive lease_generation and authenticated connection are required'
      USING ERRCODE = '22023';
  END IF;

  PERFORM 1
  FROM private.agent_continuity_tasks AS t
  WHERE t.project_key = 'scrapercreator'
    AND t.task_id = p_task_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'task was not found' USING ERRCODE = 'P0002';
  END IF;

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
  v_submit_event private.agent_continuity_events%ROWTYPE;
  v_submit_connection private.agent_connections%ROWTYPE;
  v_reviewer_principal private.agent_principals%ROWTYPE;
  v_reviewer_connection private.agent_connections%ROWTYPE;
  v_manifest private.agent_report_batches%ROWTYPE;
  v_submitter_agent_key text;
  v_submitter_principal_id uuid;
  v_submit_activity_id uuid;
  v_event_id uuid;
  v_now timestamptz;
  v_reason text;
  v_response jsonb;
  v_new_status text;
BEGIN
  v_actor := private.agent_require_capability('task.review.decide');
  v_connection_id := (v_actor->>'connection_id')::uuid;

  -- Freeze the authenticated reviewer's DB identity/connection through commit.
  -- service_role can otherwise mutate these attribution rows during the review.
  SELECT * INTO v_reviewer_principal
  FROM private.agent_principals AS p
  WHERE p.principal_id=(v_actor->>'principal_id')::uuid
  FOR SHARE;
  IF NOT FOUND
     OR v_reviewer_principal.status IS DISTINCT FROM 'active'
     OR v_reviewer_principal.agent_key IS DISTINCT FROM v_actor->>'agent_key'
     OR v_reviewer_principal.role_key IS DISTINCT FROM v_actor->>'role_key' THEN
    RAISE EXCEPTION 'authenticated reviewer principal is missing, inactive or mismatched'
      USING ERRCODE='42501';
  END IF;

  SELECT * INTO v_reviewer_connection
  FROM private.agent_connections AS c
  WHERE c.connection_id=v_connection_id
    AND c.principal_id=v_reviewer_principal.principal_id
  FOR SHARE;
  IF NOT FOUND
     OR v_reviewer_connection.status IS DISTINCT FROM 'active'
     OR v_reviewer_connection.transport_kind IS DISTINCT FROM v_actor->>'transport_kind' THEN
    RAISE EXCEPTION 'authenticated reviewer connection is missing, inactive or mismatched'
      USING ERRCODE='42501';
  END IF;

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
    'task_id', p_task_id, 'report_batch_id', p_report_batch_id,
    'decision', p_decision, 'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_review_submitted_task', v_payload
  );
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  SELECT * INTO v_task
  FROM private.agent_continuity_tasks AS t
  WHERE t.project_key='scrapercreator' AND t.task_id=p_task_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id USING ERRCODE='P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can be reviewed' USING ERRCODE='55000';
  END IF;

  SELECT
    l.activity_id,
    l.principal_id,
    l.connection_id,
    l.created_at,
    l.details,
    l.details->>'event_id' AS status_event_id,
    l.details->>'report_batch_id' AS submit_report_batch_id,
    l.details->>'report_sha256' AS submit_report_sha256,
    p.agent_key,
    p.status AS principal_status,
    p.principal_id AS submitter_principal_id,
    EXISTS (
      SELECT 1 FROM private.agent_connections AS c
      WHERE c.principal_id=p.principal_id AND c.status='active'
    ) AS has_active_connection
  INTO v_submit
  FROM private.agent_activity_log AS l
  JOIN private.agent_principals AS p ON p.principal_id=l.principal_id
  WHERE l.project_key='scrapercreator'
    AND l.task_id=p_task_id
    AND l.action='agent_update_task_status'
    AND l.outcome='success'
    AND l.details->>'status'='submitted'
  ORDER BY l.created_at DESC
  LIMIT 1
  FOR SHARE OF p;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'verified submitter activity was not found' USING ERRCODE='55000';
  END IF;
  IF v_submit.details->>'status' IS DISTINCT FROM 'submitted'
     OR v_submit.submit_report_batch_id IS DISTINCT FROM p_report_batch_id::text
     OR v_submit.submit_report_sha256 IS NULL
     OR v_submit.submit_report_sha256 !~ '^[0-9a-f]{64}$'
     OR v_submit.status_event_id IS NULL
     OR v_submit.status_event_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'submission activity does not bind the requested report batch and digest'
      USING ERRCODE='55000';
  END IF;

  IF v_task.assigned_agent_key IS NOT NULL
     AND v_task.assigned_agent_key IS DISTINCT FROM v_submit.agent_key THEN
    RAISE EXCEPTION 'latest submitter does not match the task assignee' USING ERRCODE='42501';
  END IF;
  IF (v_actor->>'principal_id')::uuid IS NOT DISTINCT FROM v_submit.submitter_principal_id THEN
    RAISE EXCEPTION 'reviewer and submitter must be different principals' USING ERRCODE='42501';
  END IF;

  -- Lock the exact submitter connection too: service_role can otherwise change or
  -- delete identity/connection rows after the attribution checks but before commit.
  SELECT * INTO v_submit_connection
  FROM private.agent_connections AS c
  WHERE c.connection_id=v_submit.connection_id
    AND c.principal_id=v_submit.principal_id
  FOR SHARE;
  IF NOT FOUND OR v_submit_connection.status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'submitter connection is missing, mismatched or inactive'
      USING ERRCODE='55000';
  END IF;

  SELECT * INTO v_submit_event
  FROM private.agent_continuity_events AS e
  WHERE e.project_key='scrapercreator'
    AND e.event_id::text=v_submit.status_event_id
  FOR SHARE;
  IF NOT FOUND
     OR v_submit_event.task_id IS DISTINCT FROM p_task_id
     OR v_submit_event.event_type IS DISTINCT FROM 'task_updated'
     OR v_submit_event.details->>'status' IS DISTINCT FROM 'submitted'
     OR v_submit_event.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_submit_event.details->>'report_sha256' IS DISTINCT FROM v_submit.submit_report_sha256 THEN
    RAISE EXCEPTION 'submission activity does not reference its exact task_updated event'
      USING ERRCODE='55000';
  END IF;

  SELECT * INTO v_manifest
  FROM private.agent_report_batches AS b
  WHERE b.project_key='scrapercreator'
    AND b.task_id=p_task_id
    AND b.batch_id=p_report_batch_id
  FOR SHARE;
  IF NOT FOUND
     OR v_manifest.status IS DISTINCT FROM 'submitted'
     OR v_manifest.target_status IS DISTINCT FROM 'submitted'
     OR v_manifest.principal_id IS DISTINCT FROM v_submit.principal_id
     OR v_manifest.connection_id IS DISTINCT FROM v_submit.connection_id
     OR v_manifest.part_count IS DISTINCT FROM v_manifest.expected_parts
     OR v_manifest.total_sha256 IS DISTINCT FROM v_submit.submit_report_sha256
     OR v_manifest.submitted_at IS NULL THEN
    RAISE EXCEPTION 'the exact report manifest is incomplete or not attributable to the submitter activity'
      USING ERRCODE='55000';
  END IF;

  PERFORM 1
  FROM private.agent_report_batch_parts AS p
  WHERE p.batch_id=p_report_batch_id
  ORDER BY p.part_number
  FOR SHARE;

  PERFORM 1
  FROM private.agent_continuity_events AS e
  JOIN private.agent_report_batch_parts AS p ON p.event_id=e.event_id
  WHERE p.batch_id=p_report_batch_id
  ORDER BY e.event_id
  FOR SHARE OF e;

  v_batch := private.agent_reconstruct_report_batch(p_task_id,p_report_batch_id);
  IF v_batch->>'found' IS DISTINCT FROM 'true'
     OR v_batch->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_batch->>'sha256' IS DISTINCT FROM v_manifest.total_sha256 THEN
    RAISE EXCEPTION 'the exact submitted report failed manifest reconstruction or SHA-256 verification'
      USING ERRCODE='22023';
  END IF;

  v_now := clock_timestamp();
  v_submitter_agent_key := v_submit.agent_key;
  v_submitter_principal_id := v_submit.submitter_principal_id;
  v_submit_activity_id := v_submit.activity_id;

  IF p_decision='accept' THEN
    v_new_status := 'completed';
    UPDATE private.agent_continuity_tasks
    SET status='completed', blocker=NULL, completed_at=v_now, updated_at=v_now,
        metadata=metadata || jsonb_build_object(
          'accepted_batch_id',p_report_batch_id,
          'accepted_report_sha256',v_batch->>'sha256',
          'review',jsonb_build_object(
            'decision','accepted','report_batch_id',p_report_batch_id,
            'report_sha256',v_batch->>'sha256','integrity_level',v_batch->>'integrity_level',
            'reviewer_agent_key',v_actor->>'agent_key','reviewer_principal_id',v_actor->>'principal_id',
            'reviewer_connection_id',v_connection_id,'submitter_agent_key',v_submitter_agent_key,
            'submit_activity_id',v_submit_activity_id,'reviewed_at',v_now,'reason',v_reason
          )
        )
    WHERE project_key='scrapercreator' AND task_id=p_task_id;
    UPDATE private.agent_task_leases
    SET released_at=v_now
    WHERE project_key='scrapercreator' AND task_id=p_task_id AND released_at IS NULL;
  ELSE
    IF v_submit.principal_status IS DISTINCT FROM 'active' OR NOT v_submit.has_active_connection THEN
      RAISE EXCEPTION 'submitter identity has no active connection; refusing to reassign the task'
        USING ERRCODE='55000';
    END IF;
    v_new_status := 'queued';
    UPDATE private.agent_continuity_tasks
    SET status='queued', blocker=NULL, completed_at=NULL,
        assigned_agent_key=v_submitter_agent_key,
        next_action='Corregir la entrega devuelta por revisión. Motivo: ' || left(v_reason,1200),
        updated_at=v_now,
        metadata=metadata || jsonb_build_object(
          'review',jsonb_build_object(
            'decision','returned_for_revision','report_batch_id',p_report_batch_id,
            'report_sha256',v_batch->>'sha256','integrity_level',v_batch->>'integrity_level',
            'reviewer_agent_key',v_actor->>'agent_key','reviewer_principal_id',v_actor->>'principal_id',
            'reviewer_connection_id',v_connection_id,'submitter_agent_key',v_submitter_agent_key,
            'submitter_principal_id',v_submitter_principal_id,'submit_activity_id',v_submit_activity_id,
            'reviewed_at',v_now,'reason',v_reason
          )
        )
    WHERE project_key='scrapercreator' AND task_id=p_task_id;
  END IF;

  INSERT INTO private.agent_continuity_events(
    project_key,task_id,event_type,importance,summary,details,source_refs
  ) VALUES (
    'scrapercreator',p_task_id,'decision','high',
    CASE WHEN p_decision='accept'
      THEN 'Coordinator accepted report batch for task ' || p_task_id
      ELSE 'Coordinator returned task ' || p_task_id || ' for revision' END,
    jsonb_build_object(
      'decision',p_decision,'reason',v_reason,'previous_status','submitted','status',v_new_status,
      'report_batch_id',p_report_batch_id,'report_sha256',v_batch->>'sha256',
      'integrity_level',v_batch->>'integrity_level','submitter_agent_key',v_submitter_agent_key,
      'submitter_principal_id',v_submitter_principal_id,'submit_activity_id',v_submit_activity_id,
      'reviewer_agent_key',v_actor->>'agent_key','reviewer_principal_id',v_actor->>'principal_id',
      'reviewer_connection_id',v_connection_id,'reviewed_at',v_now
    ),
    v_task.source_refs || jsonb_build_object('reviewed_batch_id',p_report_batch_id,
      'reviewed_report_sha256',v_batch->>'sha256')
  ) RETURNING event_id INTO v_event_id;

  UPDATE private.agent_continuity_state
  SET last_event_id=v_event_id,updated_at=v_now
  WHERE project_key='scrapercreator';

  INSERT INTO private.agent_activity_log(
    principal_id,connection_id,transport_kind,action,project_key,task_id,request_id,
    outcome,details,source_refs
  ) VALUES (
    (v_actor->>'principal_id')::uuid,v_connection_id,v_actor->>'transport_kind',
    'agent_review_submitted_task','scrapercreator',p_task_id,p_request_id,'success',
    jsonb_build_object('decision',p_decision,'reason',v_reason,'status',v_new_status,
      'report_batch_id',p_report_batch_id,'report_sha256',v_batch->>'sha256',
      'integrity_level',v_batch->>'integrity_level','submitter_agent_key',v_submitter_agent_key,
      'submit_activity_id',v_submit_activity_id,'event_id',v_event_id),
    v_task.source_refs || jsonb_build_object('report_batch_id',p_report_batch_id)
  );

  v_response := jsonb_build_object(
    'reviewed',true,'task_id',p_task_id,'decision',p_decision,'status',v_new_status,
    'report_batch_id',p_report_batch_id,'report_sha256',v_batch->>'sha256',
    'integrity_level',v_batch->>'integrity_level','submitter_agent_key',v_submitter_agent_key,
    'submit_activity_id',v_submit_activity_id,
    'reviewer_agent_key',v_actor->>'agent_key','event_id',v_event_id
  );
  PERFORM private.agent_complete_write_request(v_connection_id,p_request_id,v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_list_submitted_tasks(p_limit integer DEFAULT 25)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
  v_items jsonb;
BEGIN
  v_actor := private.agent_require_capability('task.review.read');
  IF p_limit IS NULL OR p_limit<1 OR p_limit>50 THEN
    RAISE EXCEPTION 'limit must be between 1 and 50' USING ERRCODE='22023';
  END IF;

  WITH submitted_tasks AS (
    SELECT
      t.task_id,t.title,t.priority,t.objective,t.acceptance_gate,t.next_action,
      t.assigned_agent_key,t.updated_at,
      submit.created_at AS submitted_at,
      submit.activity_id AS submission_activity_id,
      submit.principal_id AS submitter_principal_id,
      submit.connection_id AS submitter_connection_id,
      submit.details AS submit_details,
      submit.details->>'event_id' AS submission_event_id,
      submit.details->>'report_batch_id' AS submit_report_batch_id,
      submit.details->>'report_sha256' AS submit_report_sha256,
      submitter.agent_key AS submitter_agent_key,
      submitter.status AS submitter_status
    FROM private.agent_continuity_tasks AS t
    LEFT JOIN LATERAL (
      SELECT l.activity_id,l.created_at,l.principal_id,l.connection_id,l.details
      FROM private.agent_activity_log AS l
      WHERE l.project_key='scrapercreator' AND l.task_id=t.task_id
        AND l.action='agent_update_task_status' AND l.outcome='success'
        AND l.details->>'status'='submitted'
      ORDER BY l.created_at DESC LIMIT 1
    ) AS submit ON true
    LEFT JOIN private.agent_principals AS submitter
      ON submitter.principal_id=submit.principal_id
    WHERE t.project_key='scrapercreator' AND t.status='submitted'
    ORDER BY t.priority ASC,t.updated_at DESC
    LIMIT p_limit
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'task_id',s.task_id,'title',s.title,'priority',s.priority,'objective',s.objective,
    'acceptance_gate',s.acceptance_gate,'next_action',s.next_action,
    'assigned_agent_key',s.assigned_agent_key,'submitted_at',s.submitted_at,
    'submitter_agent_key',s.submitter_agent_key,'submitter_principal_id',s.submitter_principal_id,
    'submitter_status',s.submitter_status,'submission_activity_id',s.submission_activity_id,
    'submission_event_id',s.submission_event_id,
    'report_batch_id',latest_batch.report_batch_id,'report_parts_total',latest_batch.parts_total,
    'report_parts_stored',latest_batch.parts_stored,'report_last_part_at',latest_batch.last_part_at,
    'updated_at',s.updated_at
  ) ORDER BY s.priority ASC,s.updated_at DESC),'[]'::jsonb)
  INTO v_items
  FROM submitted_tasks AS s
  LEFT JOIN LATERAL (
    SELECT b.batch_id AS report_batch_id,b.expected_parts AS parts_total,
      b.part_count AS parts_stored,b.submitted_at AS last_part_at
    FROM private.agent_report_batches AS b
    JOIN private.agent_continuity_events AS e
      ON e.project_key=b.project_key AND e.task_id=b.task_id
     AND e.event_id::text=s.submission_event_id
     AND e.event_type='task_updated'
     AND e.details->>'status'='submitted'
     AND e.details->>'report_batch_id'=b.batch_id::text
     AND e.details->>'report_sha256'=b.total_sha256
    WHERE b.project_key='scrapercreator' AND b.task_id=s.task_id
      AND b.batch_id::text=s.submit_report_batch_id
      AND b.principal_id=s.submitter_principal_id
      AND b.connection_id=s.submitter_connection_id
      AND b.status='submitted' AND b.target_status='submitted'
      AND b.part_count=b.expected_parts
      AND b.total_sha256=s.submit_report_sha256
      AND b.submitted_at IS NOT NULL
    LIMIT 1
  ) AS latest_batch ON true;

  RETURN jsonb_build_object('tasks',v_items,'count',jsonb_array_length(v_items));
END;
$function$;
RESET ROLE;
REVOKE CREATE ON SCHEMA public, private FROM agent_gateway_owner;