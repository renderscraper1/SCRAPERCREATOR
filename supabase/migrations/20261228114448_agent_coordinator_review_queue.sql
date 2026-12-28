-- Coordinator-only review queue, report reconstruction, and accept/return decisions.
-- This migration is for the isolated SCRAPERCREATOR Bridge schema only.
-- It does not provision a live coordinator identity or modify scraper production.

INSERT INTO private.agent_role_capabilities(role_key, capability)
VALUES
  ('coordinator', 'task.review.read'),
  ('coordinator', 'task.review.decide')
ON CONFLICT (role_key, capability) DO NOTHING;

DELETE FROM private.agent_role_capabilities
WHERE capability IN ('task.review.read', 'task.review.decide')
  AND role_key <> 'coordinator';

CREATE INDEX IF NOT EXISTS agent_continuity_events_report_batch_idx
ON private.agent_continuity_events (
  project_key,
  task_id,
  (details->>'report_batch_id'),
  created_at ASC
)
WHERE details ? 'report_batch_id';

GRANT USAGE ON SCHEMA private, public, extensions TO agent_gateway_owner;
GRANT CREATE ON SCHEMA private, public TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION extensions.digest(bytea, text) TO agent_gateway_owner;

SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION private.agent_reconstruct_report_batch(
  p_task_id text,
  p_report_batch_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_status text;
  v_count integer;
  v_valid_count integer;
  v_distinct_count integer;
  v_min_part integer;
  v_max_part integer;
  v_min_total integer;
  v_max_total integer;
  v_declared_total integer;
  v_bad_count integer;
  v_total_bytes bigint;
  v_report text;
  v_report_chars integer;
  v_expected_count integer;
  v_expected_distinct integer;
  v_expected_hash text;
  v_actual_hash text;
  v_integrity_level text;
  v_parts jsonb;
BEGIN
  IF nullif(btrim(p_task_id), '') IS NULL OR p_report_batch_id IS NULL THEN
    RAISE EXCEPTION 'task_id and report_batch_id are required'
      USING ERRCODE = '22023';
  END IF;

  SELECT t.status
    INTO v_status
  FROM private.agent_continuity_tasks AS t
  WHERE t.project_key = 'scrapercreator'
    AND t.task_id = p_task_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;

  IF v_status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'report batch can only be read while the task is submitted'
      USING ERRCODE = '55000';
  END IF;

  WITH raw_parts AS (
    SELECT
      e.event_id,
      e.details->>'report_part' AS part_text,
      e.details->>'report_parts_total' AS total_text,
      e.details->>'report' AS report_text,
      e.details->>'report_sha256' AS report_sha256,
      jsonb_typeof(e.details->'report') AS report_json_type,
      CASE
        WHEN e.details->>'report_part' ~ '^[1-9][0-9]{0,2}$'
        THEN (e.details->>'report_part')::integer
        ELSE NULL
      END AS part_number,
      CASE
        WHEN e.details->>'report_parts_total' ~ '^[1-9][0-9]{0,2}$'
        THEN (e.details->>'report_parts_total')::integer
        ELSE NULL
      END AS parts_total
    FROM private.agent_continuity_events AS e
    WHERE e.project_key = 'scrapercreator'
      AND e.task_id = p_task_id
      AND e.details->>'report_batch_id' = p_report_batch_id::text
      AND e.tags @> ARRAY['report_chunk']::text[]
  )
  SELECT
    count(*)::integer,
    count(part_number)::integer,
    count(DISTINCT part_number)::integer,
    min(part_number),
    max(part_number),
    min(parts_total),
    max(parts_total),
    count(*) FILTER (
      WHERE part_number IS NULL
         OR parts_total IS NULL
         OR report_json_type IS DISTINCT FROM 'string'
         OR report_text IS NULL
    )::integer,
    COALESCE(sum(octet_length(report_text)), 0)::bigint,
    count(report_sha256)::integer,
    count(DISTINCT report_sha256)::integer,
    min(report_sha256)
  INTO
    v_count,
    v_valid_count,
    v_distinct_count,
    v_min_part,
    v_max_part,
    v_min_total,
    v_max_total,
    v_bad_count,
    v_total_bytes,
    v_expected_count,
    v_expected_distinct,
    v_expected_hash
  FROM raw_parts;

  IF v_count = 0 THEN
    RAISE EXCEPTION 'report batch % was not found for task %', p_report_batch_id, p_task_id
      USING ERRCODE = 'P0002';
  END IF;

  IF v_bad_count <> 0
     OR v_valid_count <> v_count
     OR v_distinct_count <> v_count
     OR v_min_total IS NULL
     OR v_min_total <> v_max_total THEN
    RAISE EXCEPTION 'report batch has invalid or inconsistent part metadata'
      USING ERRCODE = '22023';
  END IF;

  v_declared_total := v_min_total;
  IF v_declared_total < 1
     OR v_declared_total > 64
     OR v_count <> v_declared_total
     OR v_min_part <> 1
     OR v_max_part <> v_declared_total THEN
    RAISE EXCEPTION 'report batch is incomplete, duplicated, or out of range'
      USING ERRCODE = '22023';
  END IF;

  IF v_total_bytes > 1000000 THEN
    RAISE EXCEPTION 'report batch exceeds the 1 MB safety limit'
      USING ERRCODE = '54000';
  END IF;

  WITH ordered_parts AS (
    SELECT
      e.event_id,
      e.event_type,
      e.created_at,
      (e.details->>'report_part')::integer AS part_number,
      (e.details->>'report_parts_total')::integer AS parts_total,
      e.details->>'report' AS report_text
    FROM private.agent_continuity_events AS e
    WHERE e.project_key = 'scrapercreator'
      AND e.task_id = p_task_id
      AND e.details->>'report_batch_id' = p_report_batch_id::text
      AND e.tags @> ARRAY['report_chunk']::text[]
  )
  SELECT
    string_agg(report_text, '' ORDER BY part_number),
    COALESCE(sum(char_length(report_text)), 0)::integer,
    jsonb_agg(
      jsonb_build_object(
        'event_id', event_id,
        'part', part_number,
        'parts_total', parts_total,
        'bytes', octet_length(report_text),
        'event_type', event_type,
        'created_at', created_at
      )
      ORDER BY part_number
    )
  INTO v_report, v_report_chars, v_parts
  FROM ordered_parts;

  IF v_report_chars > 250000 THEN
    RAISE EXCEPTION 'report batch exceeds the 250000-character safety limit'
      USING ERRCODE = '54000';
  END IF;

  v_actual_hash := encode(
    extensions.digest(convert_to(v_report, 'UTF8'), 'sha256'),
    'hex'
  );

  IF v_expected_count = 0 THEN
    v_integrity_level := 'legacy_sequence_only';
  ELSE
    IF v_expected_count <> v_count
       OR v_expected_distinct <> 1
       OR v_expected_hash !~ '^[0-9a-f]{64}$'
       OR v_expected_hash IS DISTINCT FROM v_actual_hash THEN
      RAISE EXCEPTION 'report batch SHA-256 does not match its persisted manifest value'
        USING ERRCODE = '22023';
    END IF;
    v_integrity_level := 'sha256_verified';
  END IF;

  RETURN jsonb_build_object(
    'found', true,
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'part_count', v_count,
    'declared_parts_total', v_declared_total,
    'report_chars', v_report_chars,
    'report_bytes', v_total_bytes,
    'sha256', v_actual_hash,
    'expected_sha256', v_expected_hash,
    'integrity_level', v_integrity_level,
    'parts', v_parts,
    'report', v_report
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_list_submitted_tasks(
  p_limit integer DEFAULT 25
)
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

  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN
    RAISE EXCEPTION 'limit must be between 1 and 50'
      USING ERRCODE = '22023';
  END IF;

  WITH submitted_tasks AS (
    SELECT
      t.task_id,
      t.title,
      t.priority,
      t.objective,
      t.acceptance_gate,
      t.next_action,
      t.assigned_agent_key,
      t.updated_at,
      submit.created_at AS submitted_at,
      submit.principal_id AS submitter_principal_id,
      submit.details->>'event_id' AS submission_event_id,
      submitter.agent_key AS submitter_agent_key,
      submitter.status AS submitter_status
    FROM private.agent_continuity_tasks AS t
    LEFT JOIN LATERAL (
      SELECT l.created_at, l.principal_id, l.details
      FROM private.agent_activity_log AS l
      WHERE l.project_key = 'scrapercreator'
        AND l.task_id = t.task_id
        AND l.action = 'agent_update_task_status'
        AND l.outcome = 'success'
        AND l.details->>'status' = 'submitted'
      ORDER BY l.created_at DESC
      LIMIT 1
    ) AS submit ON true
    LEFT JOIN private.agent_principals AS submitter
      ON submitter.principal_id = submit.principal_id
    WHERE t.project_key = 'scrapercreator'
      AND t.status = 'submitted'
    ORDER BY t.priority ASC, t.updated_at DESC
    LIMIT p_limit
  )
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'task_id', s.task_id,
        'title', s.title,
        'priority', s.priority,
        'objective', s.objective,
        'acceptance_gate', s.acceptance_gate,
        'next_action', s.next_action,
        'assigned_agent_key', s.assigned_agent_key,
        'submitted_at', s.submitted_at,
        'submitter_agent_key', s.submitter_agent_key,
        'submitter_principal_id', s.submitter_principal_id,
        'submitter_status', s.submitter_status,
        'submission_event_id', s.submission_event_id,
        'report_batch_id', latest_batch.report_batch_id,
        'report_parts_total', latest_batch.parts_total,
        'report_parts_stored', latest_batch.parts_stored,
        'report_last_part_at', latest_batch.last_part_at,
        'updated_at', s.updated_at
      )
      ORDER BY s.priority ASC, s.updated_at DESC
    ),
    '[]'::jsonb
  )
  INTO v_items
  FROM submitted_tasks AS s
  LEFT JOIN LATERAL (
    SELECT
      e.details->>'report_batch_id' AS report_batch_id,
      max(
        CASE
          WHEN e.details->>'report_parts_total' ~ '^[1-9][0-9]{0,2}$'
          THEN (e.details->>'report_parts_total')::integer
          ELSE NULL
        END
      ) AS parts_total,
      count(*)::integer AS parts_stored,
      max(e.created_at) AS last_part_at
    FROM private.agent_continuity_events AS e
    WHERE e.project_key = 'scrapercreator'
      AND e.task_id = s.task_id
      AND e.tags @> ARRAY['report_chunk']::text[]
      AND e.details->>'report_batch_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      AND (
        s.submitted_at IS NULL
        OR e.created_at <= s.submitted_at
      )
    GROUP BY e.details->>'report_batch_id'
    ORDER BY max(e.created_at) DESC
    LIMIT 1
  ) AS latest_batch ON true;

  RETURN jsonb_build_object('tasks', v_items, 'count', jsonb_array_length(v_items));
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_read_report_batch(
  p_task_id text,
  p_report_batch_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
BEGIN
  v_actor := private.agent_require_capability('task.review.read');
  RETURN private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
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

COMMENT ON FUNCTION private.agent_reconstruct_report_batch(text, uuid) IS
  'Internal coordinator review helper. Validates exact task/batch, contiguous unique parts and legacy or persisted SHA-256 integrity.';

COMMENT ON FUNCTION public.agent_list_submitted_tasks(integer) IS
  'Coordinator-only review queue; returns tasks currently in submitted state and the latest batch metadata.';

COMMENT ON FUNCTION public.agent_read_report_batch(text, uuid) IS
  'Coordinator-only report viewer. Reconstructs and validates the complete ordered report batch.';

COMMENT ON FUNCTION public.agent_review_submitted_task(text, uuid, text, text, uuid) IS
  'Coordinator-only idempotent review action. Accepts a validated submitted batch or returns it for revision to its verified active submitter.';

-- The functions were created as agent_gateway_owner. Revoke PUBLIC while
-- acting as their owner, then grant only the intended client roles explicitly.
SET ROLE agent_gateway_owner;
REVOKE ALL ON FUNCTION private.agent_reconstruct_report_batch(text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.agent_list_submitted_tasks(integer)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.agent_read_report_batch(text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.agent_review_submitted_task(text, uuid, text, text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION private.agent_reconstruct_report_batch(text, uuid)
  TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION public.agent_list_submitted_tasks(integer)
  TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_read_report_batch(text, uuid)
  TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_review_submitted_task(text, uuid, text, text, uuid)
  TO authenticated, service_role;
RESET ROLE;

REVOKE CREATE ON SCHEMA private, public FROM agent_gateway_owner;
