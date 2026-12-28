-- Durable report-batch manifests, per-part checksums and reload recovery.
-- Sandbox / PR branch only. Legacy report events are never rewritten or deleted.

CREATE TABLE IF NOT EXISTS private.agent_report_batches (
  batch_id uuid PRIMARY KEY,
  project_key text NOT NULL DEFAULT 'scrapercreator',
  task_id text NOT NULL,
  principal_id uuid NOT NULL,
  connection_id uuid NOT NULL,
  lease_generation bigint NOT NULL CHECK (lease_generation > 0),
  expected_parts smallint NOT NULL CHECK (expected_parts BETWEEN 1 AND 64),
  summary text NOT NULL DEFAULT '',
  next_action text NOT NULL DEFAULT '',
  target_status text NOT NULL CHECK (target_status IN ('submitted','blocked','in_progress')),
  status text NOT NULL DEFAULT 'receiving'
    CHECK (status IN ('receiving','complete','submitted','archived','abandoned')),
  part_count smallint NOT NULL DEFAULT 0 CHECK (part_count BETWEEN 0 AND 64),
  total_bytes integer NOT NULL DEFAULT 0 CHECK (total_bytes BETWEEN 0 AND 1000000),
  total_chars integer,
  total_sha256 text,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  completed_at timestamptz,
  submitted_at timestamptz,
  abandoned_at timestamptz,
  CONSTRAINT agent_report_batches_project_task_fk
    FOREIGN KEY (project_key, task_id)
    REFERENCES private.agent_continuity_tasks(project_key, task_id)
    ON DELETE RESTRICT,
  CONSTRAINT agent_report_batches_principal_fk
    FOREIGN KEY (principal_id)
    REFERENCES private.agent_principals(principal_id)
    ON DELETE RESTRICT,
  CONSTRAINT agent_report_batches_connection_fk
    FOREIGN KEY (connection_id)
    REFERENCES private.agent_connections(connection_id)
    ON DELETE RESTRICT,
  CONSTRAINT agent_report_batches_digest_check
    CHECK (total_sha256 IS NULL OR total_sha256 ~ '^[0-9a-f]{64}$'),
  CONSTRAINT agent_report_batches_summary_check
    CHECK (length(summary) <= 600 AND length(next_action) <= 1000),
  CONSTRAINT agent_report_batches_state_timestamps_check
    CHECK (
      (status = 'receiving' AND completed_at IS NULL AND submitted_at IS NULL AND abandoned_at IS NULL AND total_sha256 IS NULL)
      OR (status = 'complete' AND completed_at IS NOT NULL AND submitted_at IS NULL AND abandoned_at IS NULL AND total_sha256 IS NOT NULL)
      OR (status = 'submitted' AND completed_at IS NOT NULL AND submitted_at IS NOT NULL AND abandoned_at IS NULL AND total_sha256 IS NOT NULL)
      OR (status = 'archived' AND completed_at IS NOT NULL AND submitted_at IS NULL AND abandoned_at IS NULL AND total_sha256 IS NOT NULL)
      OR (status = 'abandoned' AND abandoned_at IS NOT NULL)
    )
);

CREATE UNIQUE INDEX IF NOT EXISTS agent_report_batches_one_receiving_per_task_idx
ON private.agent_report_batches(project_key, task_id)
WHERE status = 'receiving';

CREATE INDEX IF NOT EXISTS agent_report_batches_active_owner_idx
ON private.agent_report_batches(project_key, task_id, connection_id, lease_generation, status, created_at DESC);

CREATE TABLE IF NOT EXISTS private.agent_report_batch_parts (
  batch_id uuid NOT NULL
    REFERENCES private.agent_report_batches(batch_id)
    ON DELETE RESTRICT,
  part_number smallint NOT NULL CHECK (part_number BETWEEN 1 AND 64),
  parts_total smallint NOT NULL CHECK (parts_total BETWEEN 1 AND 64),
  event_id uuid NOT NULL UNIQUE
    REFERENCES private.agent_continuity_events(event_id)
    ON DELETE RESTRICT,
  part_bytes integer NOT NULL CHECK (part_bytes BETWEEN 1 AND 8000),
  part_sha256 text NOT NULL CHECK (part_sha256 ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (batch_id, part_number),
  CHECK (part_number <= parts_total)
);

CREATE INDEX IF NOT EXISTS agent_report_batch_parts_event_idx
ON private.agent_report_batch_parts(event_id);

ALTER TABLE private.agent_report_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_report_batches FORCE ROW LEVEL SECURITY;
ALTER TABLE private.agent_report_batch_parts ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_report_batch_parts FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS agent_gateway_owner_all ON private.agent_report_batches;
CREATE POLICY agent_gateway_owner_all
ON private.agent_report_batches
FOR ALL
TO agent_gateway_owner
USING (true)
WITH CHECK (true);

DROP POLICY IF EXISTS agent_gateway_owner_all ON private.agent_report_batch_parts;
CREATE POLICY agent_gateway_owner_all
ON private.agent_report_batch_parts
FOR ALL
TO agent_gateway_owner
USING (true)
WITH CHECK (true);

REVOKE ALL ON TABLE private.agent_report_batches FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE private.agent_report_batch_parts FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE ON TABLE private.agent_report_batches TO agent_gateway_owner;
GRANT SELECT, INSERT, UPDATE ON TABLE private.agent_report_batch_parts TO agent_gateway_owner;

GRANT USAGE ON SCHEMA private, public, extensions TO agent_gateway_owner;
GRANT CREATE ON SCHEMA private, public TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION extensions.digest(bytea, text) TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION private.record_agent_continuity_event(text,text,text,jsonb,text,text,jsonb,text[]) TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION private.agent_require_capability(text) TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION private.agent_assert_task_lease(text,bigint,uuid) TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION private.agent_begin_write_request(uuid,uuid,text,jsonb) TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION private.agent_complete_write_request(uuid,uuid,jsonb) TO agent_gateway_owner;

SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION private.agent_report_batch_payload(
  p_batch_id uuid
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
  SELECT jsonb_build_object(
    'found', true,
    'batch_id', b.batch_id,
    'task_id', b.task_id,
    'expected_parts', b.expected_parts,
    'part_count', b.part_count,
    'summary', b.summary,
    'next_action', b.next_action,
    'target_status', b.target_status,
    'status', b.status,
    'total_bytes', b.total_bytes,
    'total_chars', b.total_chars,
    'total_sha256', b.total_sha256,
    'created_at', b.created_at,
    'updated_at', b.updated_at,
    'completed_at', b.completed_at,
    'submitted_at', b.submitted_at,
    'parts', COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'part_number', p.part_number,
          'parts_total', p.parts_total,
          'event_id', p.event_id,
          'part_bytes', p.part_bytes,
          'part_sha256', p.part_sha256,
          'created_at', p.created_at
        )
        ORDER BY p.part_number
      )
      FROM private.agent_report_batch_parts AS p
      WHERE p.batch_id = b.batch_id
    ), '[]'::jsonb)
  )
  FROM private.agent_report_batches AS b
  WHERE b.batch_id = p_batch_id;
$function$;

CREATE OR REPLACE FUNCTION public.agent_get_active_report_batch(
  p_task_id text,
  p_lease_generation bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_batch_id uuid;
  v_result jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.event.append');
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF nullif(btrim(p_task_id), '') IS NULL OR p_lease_generation IS NULL OR p_lease_generation <= 0 THEN
    RAISE EXCEPTION 'task_id and positive lease_generation are required'
      USING ERRCODE = '22023';
  END IF;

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

  PERFORM private.agent_assert_task_lease(p_task_id, p_lease_generation, v_connection_id);

  SELECT b.batch_id
    INTO v_batch_id
  FROM private.agent_report_batches AS b
  WHERE b.project_key = 'scrapercreator'
    AND b.task_id = p_task_id
    AND b.connection_id = v_connection_id
    AND b.principal_id = (v_actor->>'principal_id')::uuid
    AND b.lease_generation = p_lease_generation
    AND b.status IN ('receiving','complete')
  ORDER BY CASE WHEN b.status = 'receiving' THEN 0 ELSE 1 END, b.created_at DESC
  LIMIT 1;

  IF v_batch_id IS NULL THEN
    RETURN jsonb_build_object('found', false);
  END IF;

  v_result := private.agent_report_batch_payload(v_batch_id);
  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_start_or_resume_report_batch(
  p_task_id text,
  p_lease_generation bigint,
  p_batch_id uuid,
  p_expected_parts integer,
  p_summary text,
  p_next_action text,
  p_target_status text,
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
  v_batch private.agent_report_batches%ROWTYPE;
  v_response jsonb;
  v_created boolean := false;
BEGIN
  v_actor := private.agent_require_capability('memory.event.append');
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF p_request_id IS NULL
     OR nullif(btrim(p_task_id), '') IS NULL
     OR p_lease_generation IS NULL OR p_lease_generation <= 0
     OR p_batch_id IS NULL
     OR p_expected_parts IS NULL OR p_expected_parts < 1 OR p_expected_parts > 64
     OR p_target_status IS NULL OR p_target_status NOT IN ('submitted','blocked','in_progress')
     OR length(COALESCE(p_summary, '')) > 600
     OR length(COALESCE(p_next_action, '')) > 1000 THEN
    RAISE EXCEPTION 'invalid report batch manifest request'
      USING ERRCODE = '22023';
  END IF;

  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'lease_generation', p_lease_generation,
    'batch_id', p_batch_id,
    'expected_parts', p_expected_parts,
    'summary', COALESCE(p_summary, ''),
    'next_action', COALESCE(p_next_action, ''),
    'target_status', p_target_status
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_start_or_resume_report_batch', v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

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

  IF v_task.status IS DISTINCT FROM 'in_progress' THEN
    RAISE EXCEPTION 'report batches can only be created under an in_progress task lease'
      USING ERRCODE = '55000';
  END IF;

  PERFORM private.agent_assert_task_lease(p_task_id, p_lease_generation, v_connection_id);

  -- A reclaimed task may have a receiving manifest owned by an older lease.
  -- Preserve its event evidence, but make the stale draft non-resumable.
  UPDATE private.agent_report_batches
  SET status = 'abandoned',
      abandoned_at = clock_timestamp(),
      updated_at = clock_timestamp()
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id
    AND status = 'receiving'
    AND (connection_id IS DISTINCT FROM v_connection_id
      OR lease_generation IS DISTINCT FROM p_lease_generation);

  SELECT *
    INTO v_batch
  FROM private.agent_report_batches
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id
    AND status = 'receiving'
  FOR UPDATE;

  IF FOUND THEN
    IF v_batch.connection_id IS DISTINCT FROM v_connection_id
       OR v_batch.principal_id IS DISTINCT FROM (v_actor->>'principal_id')::uuid
       OR v_batch.lease_generation IS DISTINCT FROM p_lease_generation
       OR v_batch.expected_parts IS DISTINCT FROM p_expected_parts
       OR v_batch.summary IS DISTINCT FROM COALESCE(p_summary, '')
       OR v_batch.next_action IS DISTINCT FROM COALESCE(p_next_action, '')
       OR v_batch.target_status IS DISTINCT FROM p_target_status THEN
      RAISE EXCEPTION 'a receiving report batch already exists with different metadata; resume it or abandon it first'
        USING ERRCODE = '55000';
    END IF;
  ELSE
    SELECT *
      INTO v_batch
    FROM private.agent_report_batches
    WHERE batch_id = p_batch_id
    FOR UPDATE;

    IF FOUND THEN
      IF v_batch.project_key IS DISTINCT FROM 'scrapercreator'
         OR v_batch.task_id IS DISTINCT FROM p_task_id
         OR v_batch.connection_id IS DISTINCT FROM v_connection_id
         OR v_batch.principal_id IS DISTINCT FROM (v_actor->>'principal_id')::uuid
         OR v_batch.lease_generation IS DISTINCT FROM p_lease_generation
         OR v_batch.expected_parts IS DISTINCT FROM p_expected_parts
         OR v_batch.summary IS DISTINCT FROM COALESCE(p_summary, '')
         OR v_batch.next_action IS DISTINCT FROM COALESCE(p_next_action, '')
         OR v_batch.target_status IS DISTINCT FROM p_target_status
         OR v_batch.status NOT IN ('complete') THEN
        RAISE EXCEPTION 'batch_id is already bound to a different or non-resumable manifest'
          USING ERRCODE = '42501';
      END IF;
    ELSE
      INSERT INTO private.agent_report_batches (
        batch_id, project_key, task_id, principal_id, connection_id,
        lease_generation, expected_parts, summary, next_action, target_status, status
      )
      VALUES (
        p_batch_id, 'scrapercreator', p_task_id,
        (v_actor->>'principal_id')::uuid, v_connection_id,
        p_lease_generation, p_expected_parts, COALESCE(p_summary, ''),
        COALESCE(p_next_action, ''), p_target_status, 'receiving'
      )
      RETURNING * INTO v_batch;
      v_created := true;
    END IF;
  END IF;

  v_response := private.agent_report_batch_payload(v_batch.batch_id)
    || jsonb_build_object('created', v_created);

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_start_or_resume_report_batch',
    'scrapercreator', p_task_id, p_request_id, 'success',
    jsonb_build_object(
      'batch_id', v_batch.batch_id,
      'status', v_batch.status,
      'created', v_created,
      'expected_parts', v_batch.expected_parts
    ),
    v_task.source_refs || jsonb_build_object('report_batch_id', v_batch.batch_id)
  );

  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_append_report_batch_part(
  p_task_id text,
  p_lease_generation bigint,
  p_batch_id uuid,
  p_part_number integer,
  p_parts_total integer,
  p_report text,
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
  v_batch private.agent_report_batches%ROWTYPE;
  v_existing private.agent_report_batch_parts%ROWTYPE;
  v_event_id uuid;
  v_hash text;
  v_bytes integer;
  v_part_count integer;
  v_total_bytes integer;
  v_response jsonb;
  v_details jsonb;
  v_refs jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.event.append');
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF p_request_id IS NULL
     OR nullif(btrim(p_task_id), '') IS NULL
     OR p_lease_generation IS NULL OR p_lease_generation <= 0
     OR p_batch_id IS NULL
     OR p_part_number IS NULL OR p_parts_total IS NULL
     OR p_parts_total < 1 OR p_parts_total > 64
     OR p_part_number < 1 OR p_part_number > p_parts_total
     OR p_report IS NULL OR length(p_report) = 0
     OR octet_length(p_report) > 8000 THEN
    RAISE EXCEPTION 'invalid report batch part payload'
      USING ERRCODE = '22023';
  END IF;

  v_bytes := octet_length(p_report);
  v_hash := encode(extensions.digest(convert_to(p_report, 'UTF8'), 'sha256'), 'hex');
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'lease_generation', p_lease_generation,
    'batch_id', p_batch_id,
    'part_number', p_part_number,
    'parts_total', p_parts_total,
    'report', p_report
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_append_report_batch_part', v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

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

  PERFORM private.agent_assert_task_lease(p_task_id, p_lease_generation, v_connection_id);

  SELECT *
    INTO v_batch
  FROM private.agent_report_batches
  WHERE batch_id = p_batch_id
    AND project_key = 'scrapercreator'
    AND task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND
     OR v_batch.connection_id IS DISTINCT FROM v_connection_id
     OR v_batch.principal_id IS DISTINCT FROM (v_actor->>'principal_id')::uuid
     OR v_batch.lease_generation IS DISTINCT FROM p_lease_generation
     OR v_batch.expected_parts IS DISTINCT FROM p_parts_total THEN
    RAISE EXCEPTION 'report batch does not belong to this authenticated task lease'
      USING ERRCODE = '42501';
  END IF;

  SELECT *
    INTO v_existing
  FROM private.agent_report_batch_parts
  WHERE batch_id = p_batch_id
    AND part_number = p_part_number
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.part_sha256 IS DISTINCT FROM v_hash
       OR v_existing.part_bytes IS DISTINCT FROM v_bytes
       OR v_existing.parts_total IS DISTINCT FROM p_parts_total THEN
      RAISE EXCEPTION 'report part index already exists with different content'
        USING ERRCODE = '22023';
    END IF;

    v_response := jsonb_build_object(
      'saved', true,
      'replayed_part', true,
      'batch_id', p_batch_id,
      'part_number', p_part_number,
      'part_sha256', v_hash,
      'event_id', v_existing.event_id
    );
    PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
    RETURN v_response;
  END IF;

  IF v_batch.status IS DISTINCT FROM 'receiving' THEN
    RAISE EXCEPTION 'new parts can only be appended to a receiving batch'
      USING ERRCODE = '55000';
  END IF;

  v_details := jsonb_build_object(
    'report', p_report,
    'report_sha256', v_hash,
    'report_bytes', v_bytes,
    'submitted_via', 'scrapercreator_free_bridge',
    'next_action', v_batch.next_action,
    'handoff', 'manual_copy_paste',
    'manifest_version', 1,
    'report_batch_id', p_batch_id,
    'report_part', p_part_number,
    'report_parts_total', p_parts_total
  );
  v_refs := jsonb_build_object(
    'transport', 'human_operator',
    'handoff', 'manual_chatgpt_free',
    'task_id', p_task_id,
    'report_batch_id', p_batch_id,
    'report_part', p_part_number,
    'report_parts_total', p_parts_total,
    'manifest_version', 1
  );

  v_event_id := private.record_agent_continuity_event(
    'scrapercreator',
    'progress',
    left(COALESCE(v_batch.summary, 'Informe recibido'), 1600)
      || ' · informe ' || p_part_number || '/' || p_parts_total,
    v_details,
    p_task_id,
    'normal',
    v_refs,
    ARRAY['free_bridge','manual_handoff','report_chunk','durable_manifest_v1']
  );

  INSERT INTO private.agent_report_batch_parts (
    batch_id, part_number, parts_total, event_id, part_bytes, part_sha256
  )
  VALUES (p_batch_id, p_part_number, p_parts_total, v_event_id, v_bytes, v_hash);

  SELECT count(*)::integer, COALESCE(sum(part_bytes), 0)::integer
    INTO v_part_count, v_total_bytes
  FROM private.agent_report_batch_parts
  WHERE batch_id = p_batch_id;

  UPDATE private.agent_report_batches
  SET part_count = v_part_count,
      total_bytes = v_total_bytes,
      updated_at = clock_timestamp()
  WHERE batch_id = p_batch_id;

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_append_report_batch_part',
    'scrapercreator', p_task_id, p_request_id, 'success',
    jsonb_build_object(
      'batch_id', p_batch_id,
      'part_number', p_part_number,
      'parts_total', p_parts_total,
      'part_bytes', v_bytes,
      'part_sha256', v_hash,
      'event_id', v_event_id
    ),
    v_refs
  );

  v_response := jsonb_build_object(
    'saved', true,
    'replayed_part', false,
    'batch_id', p_batch_id,
    'part_number', p_part_number,
    'part_sha256', v_hash,
    'event_id', v_event_id,
    'part_count', v_part_count,
    'total_bytes', v_total_bytes
  );

  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_finalize_report_batch(
  p_task_id text,
  p_lease_generation bigint,
  p_batch_id uuid,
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
  v_batch private.agent_report_batches%ROWTYPE;
  v_count integer;
  v_distinct integer;
  v_min_part integer;
  v_max_part integer;
  v_min_total integer;
  v_max_total integer;
  v_bad_count integer;
  v_bytes integer;
  v_chars integer;
  v_report text;
  v_hash text;
  v_event_id uuid;
  v_response jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.event.append');
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF p_request_id IS NULL OR nullif(btrim(p_task_id), '') IS NULL
     OR p_batch_id IS NULL OR p_lease_generation IS NULL OR p_lease_generation <= 0 THEN
    RAISE EXCEPTION 'task_id, batch_id, positive lease_generation and request_id are required'
      USING ERRCODE = '22023';
  END IF;

  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'lease_generation', p_lease_generation,
    'batch_id', p_batch_id
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_finalize_report_batch', v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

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

  PERFORM private.agent_assert_task_lease(p_task_id, p_lease_generation, v_connection_id);

  SELECT *
    INTO v_batch
  FROM private.agent_report_batches
  WHERE batch_id = p_batch_id
    AND project_key = 'scrapercreator'
    AND task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND
     OR v_batch.connection_id IS DISTINCT FROM v_connection_id
     OR v_batch.principal_id IS DISTINCT FROM (v_actor->>'principal_id')::uuid
     OR v_batch.lease_generation IS DISTINCT FROM p_lease_generation THEN
    RAISE EXCEPTION 'report batch does not belong to this authenticated task lease'
      USING ERRCODE = '42501';
  END IF;

  IF v_batch.status NOT IN ('receiving','complete') THEN
    RAISE EXCEPTION 'only a receiving or complete batch can be finalized'
      USING ERRCODE = '55000';
  END IF;

  SELECT
    count(*)::integer,
    count(DISTINCT p.part_number)::integer,
    min(p.part_number),
    max(p.part_number),
    min(p.parts_total),
    max(p.parts_total),
    count(*) FILTER (
      WHERE p.parts_total IS DISTINCT FROM v_batch.expected_parts
         OR p.part_bytes IS DISTINCT FROM octet_length(e.details->>'report')
         OR p.part_sha256 IS DISTINCT FROM encode(
              extensions.digest(convert_to(e.details->>'report', 'UTF8'), 'sha256'),
              'hex'
            )
         OR e.details->>'report_sha256' IS DISTINCT FROM p.part_sha256
         OR e.details->>'report_part' IS DISTINCT FROM p.part_number::text
         OR e.details->>'report_parts_total' IS DISTINCT FROM p.parts_total::text
         OR jsonb_typeof(e.details->'report') IS DISTINCT FROM 'string'
    )::integer,
    COALESCE(sum(p.part_bytes), 0)::integer,
    COALESCE(sum(char_length(e.details->>'report')), 0)::integer,
    string_agg(e.details->>'report', '' ORDER BY p.part_number)
  INTO
    v_count, v_distinct, v_min_part, v_max_part, v_min_total, v_max_total,
    v_bad_count, v_bytes, v_chars, v_report
  FROM private.agent_report_batch_parts AS p
  JOIN private.agent_continuity_events AS e ON e.event_id = p.event_id
  WHERE p.batch_id = p_batch_id;

  IF v_count <> v_batch.expected_parts
     OR v_distinct <> v_batch.expected_parts
     OR v_min_part <> 1
     OR v_max_part <> v_batch.expected_parts
     OR v_min_total <> v_batch.expected_parts
     OR v_max_total <> v_batch.expected_parts
     OR v_bad_count <> 0 THEN
    RAISE EXCEPTION 'report batch is incomplete or part integrity validation failed'
      USING ERRCODE = '22023';
  END IF;

  IF v_chars > 250000 OR v_bytes > 1000000 THEN
    RAISE EXCEPTION 'report batch exceeds the maximum total size'
      USING ERRCODE = '54000';
  END IF;

  v_hash := encode(extensions.digest(convert_to(v_report, 'UTF8'), 'sha256'), 'hex');

  IF v_batch.status = 'receiving' THEN
    UPDATE private.agent_report_batches
    SET status = 'complete',
        part_count = v_count,
        total_bytes = v_bytes,
        total_chars = v_chars,
        total_sha256 = v_hash,
        completed_at = clock_timestamp(),
        updated_at = clock_timestamp()
    WHERE batch_id = p_batch_id
    RETURNING * INTO v_batch;

    v_event_id := private.record_agent_continuity_event(
      'scrapercreator',
      'test_result',
      'Report batch ' || p_batch_id::text || ' finalized with verified SHA-256',
      jsonb_build_object(
        'batch_id', p_batch_id,
        'task_id', p_task_id,
        'part_count', v_count,
        'total_bytes', v_bytes,
        'total_chars', v_chars,
        'total_sha256', v_hash,
        'integrity_level', 'sha256_verified'
      ),
      p_task_id,
      'high',
      v_task.source_refs || jsonb_build_object('report_batch_id', p_batch_id, 'report_sha256', v_hash),
      ARRAY['free_bridge','report_batch_manifest','report_batch_complete']
    );
  ELSE
    IF v_batch.total_sha256 IS DISTINCT FROM v_hash
       OR v_batch.total_bytes IS DISTINCT FROM v_bytes
       OR v_batch.total_chars IS DISTINCT FROM v_chars THEN
      RAISE EXCEPTION 'completed report batch no longer matches its stored digest'
        USING ERRCODE = '22023';
    END IF;
    v_event_id := NULL;
  END IF;

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_finalize_report_batch',
    'scrapercreator', p_task_id, p_request_id, 'success',
    jsonb_build_object(
      'batch_id', p_batch_id,
      'status', v_batch.status,
      'part_count', v_count,
      'total_bytes', v_bytes,
      'total_chars', v_chars,
      'total_sha256', v_hash,
      'event_id', v_event_id
    ),
    v_task.source_refs || jsonb_build_object('report_batch_id', p_batch_id, 'report_sha256', v_hash)
  );

  v_response := private.agent_report_batch_payload(p_batch_id)
    || jsonb_build_object(
      'finalized', true,
      'integrity_level', 'sha256_verified',
      'final_event_id', v_event_id
    );

  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_abandon_report_batch(
  p_task_id text,
  p_lease_generation bigint,
  p_batch_id uuid,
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
  v_batch private.agent_report_batches%ROWTYPE;
  v_response jsonb;
BEGIN
  v_actor := private.agent_require_capability('memory.event.append');
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF p_request_id IS NULL OR nullif(btrim(p_task_id), '') IS NULL
     OR p_batch_id IS NULL OR p_lease_generation IS NULL OR p_lease_generation <= 0 THEN
    RAISE EXCEPTION 'task_id, batch_id, positive lease_generation and request_id are required'
      USING ERRCODE = '22023';
  END IF;

  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'lease_generation', p_lease_generation,
    'batch_id', p_batch_id
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_abandon_report_batch', v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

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

  PERFORM private.agent_assert_task_lease(p_task_id, p_lease_generation, v_connection_id);

  SELECT *
    INTO v_batch
  FROM private.agent_report_batches
  WHERE batch_id = p_batch_id
    AND project_key = 'scrapercreator'
    AND task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND
     OR v_batch.connection_id IS DISTINCT FROM v_connection_id
     OR v_batch.principal_id IS DISTINCT FROM (v_actor->>'principal_id')::uuid
     OR v_batch.lease_generation IS DISTINCT FROM p_lease_generation THEN
    RAISE EXCEPTION 'report batch does not belong to this authenticated task lease'
      USING ERRCODE = '42501';
  END IF;

  IF v_batch.status IS DISTINCT FROM 'receiving' THEN
    RAISE EXCEPTION 'only a receiving batch can be abandoned'
      USING ERRCODE = '55000';
  END IF;

  UPDATE private.agent_report_batches
  SET status = 'abandoned',
      abandoned_at = clock_timestamp(),
      updated_at = clock_timestamp()
  WHERE batch_id = p_batch_id;

  v_response := jsonb_build_object(
    'abandoned', true,
    'batch_id', p_batch_id,
    'preserved_parts', v_batch.part_count
  );

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid, v_connection_id,
    v_actor->>'transport_kind', 'agent_abandon_report_batch',
    'scrapercreator', p_task_id, p_request_id, 'success',
    v_response,
    v_task.source_refs || jsonb_build_object('report_batch_id', p_batch_id)
  );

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
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_payload jsonb;
  v_replay jsonb;
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_batch private.agent_report_batches%ROWTYPE;
  v_has_batch boolean := false;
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
    IF v_task.status IS DISTINCT FROM 'submitted' THEN
      RAISE EXCEPTION 'only a submitted task can be accepted'
        USING ERRCODE = '55000';
    END IF;

    IF EXISTS (
      SELECT 1 FROM private.agent_report_batches
      WHERE project_key = 'scrapercreator' AND task_id = p_task_id
        AND status = 'submitted'
    ) THEN
      RAISE EXCEPTION 'manifest-backed reports must be accepted through agent_review_submitted_task'
        USING ERRCODE = '55000';
    END IF;
  ELSE
    PERFORM private.agent_assert_task_lease(
      p_task_id, p_lease_generation, v_connection_id
    );
  END IF;

  IF p_status = 'submitted' THEN
    SELECT *
      INTO v_batch
    FROM private.agent_report_batches
    WHERE project_key = 'scrapercreator'
      AND task_id = p_task_id
      AND principal_id = (v_actor->>'principal_id')::uuid
      AND connection_id = v_connection_id
      AND lease_generation = p_lease_generation
      AND target_status = 'submitted'
      AND status = 'complete'
    ORDER BY created_at DESC
    LIMIT 1
    FOR UPDATE;

    IF NOT FOUND OR v_batch.total_sha256 IS NULL THEN
      RAISE EXCEPTION 'a complete, server-verified report manifest for this lease is required before submitted'
        USING ERRCODE = '55000';
    END IF;
    v_has_batch := true;
  ELSIF p_status IN ('blocked','in_progress') THEN
    SELECT *
      INTO v_batch
    FROM private.agent_report_batches
    WHERE project_key = 'scrapercreator'
      AND task_id = p_task_id
      AND principal_id = (v_actor->>'principal_id')::uuid
      AND connection_id = v_connection_id
      AND lease_generation = p_lease_generation
      AND target_status = p_status
      AND status = 'complete'
    ORDER BY created_at DESC
    LIMIT 1
    FOR UPDATE;
    v_has_batch := FOUND;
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

  IF v_has_batch THEN
    UPDATE private.agent_report_batches
    SET status = CASE WHEN p_status = 'submitted' THEN 'submitted' ELSE 'archived' END,
        submitted_at = CASE WHEN p_status = 'submitted' THEN clock_timestamp() ELSE NULL END,
        updated_at = clock_timestamp()
    WHERE batch_id = v_batch.batch_id
      AND status = 'complete';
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
      'report_batch_id', CASE WHEN v_has_batch THEN v_batch.batch_id ELSE NULL END,
      'report_sha256', CASE WHEN v_has_batch THEN v_batch.total_sha256 ELSE NULL END,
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
      'report_batch_id', CASE WHEN v_has_batch THEN v_batch.batch_id ELSE NULL END,
      'report_sha256', CASE WHEN v_has_batch THEN v_batch.total_sha256 ELSE NULL END,
      'accepted_by', CASE WHEN p_status = 'completed' THEN v_actor->>'agent_key' ELSE NULL END
    ),
    v_task.source_refs || CASE WHEN v_has_batch
      THEN jsonb_build_object('report_batch_id', v_batch.batch_id, 'report_sha256', v_batch.total_sha256)
      ELSE '{}'::jsonb END
  );

  v_response := jsonb_build_object(
    'updated', true,
    'task_id', p_task_id,
    'status', p_status,
    'blocker', v_task.blocker,
    'report_batch_id', CASE WHEN v_has_batch THEN v_batch.batch_id ELSE NULL END,
    'report_sha256', CASE WHEN v_has_batch THEN v_batch.total_sha256 ELSE NULL END,
    'event_id', v_event_id
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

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
  v_manifest private.agent_report_batches%ROWTYPE;
  v_manifest_count integer;
  v_manifest_distinct integer;
  v_manifest_bad integer;
  v_manifest_bytes integer;
  v_manifest_chars integer;
  v_manifest_report text;
  v_manifest_hash text;
  v_manifest_parts jsonb;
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

  SELECT *
    INTO v_manifest
  FROM private.agent_report_batches
  WHERE batch_id = p_report_batch_id
    AND project_key = 'scrapercreator'
    AND task_id = p_task_id;

  IF FOUND THEN
    IF v_manifest.status IS DISTINCT FROM 'submitted'
       OR v_manifest.total_sha256 IS NULL THEN
      RAISE EXCEPTION 'manifest-backed report is not in submitted state'
        USING ERRCODE = '55000';
    END IF;

    SELECT
      count(*)::integer,
      count(DISTINCT p.part_number)::integer,
      count(*) FILTER (
        WHERE p.parts_total IS DISTINCT FROM v_manifest.expected_parts
           OR p.part_bytes IS DISTINCT FROM octet_length(e.details->>'report')
           OR p.part_sha256 IS DISTINCT FROM encode(
                extensions.digest(convert_to(e.details->>'report', 'UTF8'), 'sha256'),
                'hex'
              )
           OR e.details->>'report_sha256' IS DISTINCT FROM p.part_sha256
           OR e.details->>'report_part' IS DISTINCT FROM p.part_number::text
           OR e.details->>'report_parts_total' IS DISTINCT FROM p.parts_total::text
           OR jsonb_typeof(e.details->'report') IS DISTINCT FROM 'string'
      )::integer,
      COALESCE(sum(p.part_bytes), 0)::integer,
      COALESCE(sum(char_length(e.details->>'report')), 0)::integer,
      string_agg(e.details->>'report', '' ORDER BY p.part_number),
      jsonb_agg(
        jsonb_build_object(
          'event_id', e.event_id,
          'part', p.part_number,
          'parts_total', p.parts_total,
          'bytes', p.part_bytes,
          'sha256', p.part_sha256,
          'event_type', e.event_type,
          'created_at', e.created_at
        )
        ORDER BY p.part_number
      )
    INTO
      v_manifest_count, v_manifest_distinct, v_manifest_bad,
      v_manifest_bytes, v_manifest_chars, v_manifest_report, v_manifest_parts
    FROM private.agent_report_batch_parts AS p
    JOIN private.agent_continuity_events AS e ON e.event_id = p.event_id
    WHERE p.batch_id = p_report_batch_id;

    v_manifest_hash := encode(
      extensions.digest(convert_to(v_manifest_report, 'UTF8'), 'sha256'),
      'hex'
    );

    IF v_manifest_count <> v_manifest.expected_parts
       OR v_manifest_distinct <> v_manifest.expected_parts
       OR v_manifest_bad <> 0
       OR v_manifest_bytes IS DISTINCT FROM v_manifest.total_bytes
       OR v_manifest_chars IS DISTINCT FROM v_manifest.total_chars
       OR v_manifest_hash IS DISTINCT FROM v_manifest.total_sha256 THEN
      RAISE EXCEPTION 'stored report manifest or SHA-256 verification failed'
        USING ERRCODE = '22023';
    END IF;

    RETURN jsonb_build_object(
      'found', true,
      'task_id', p_task_id,
      'report_batch_id', p_report_batch_id,
      'part_count', v_manifest_count,
      'declared_parts_total', v_manifest.expected_parts,
      'report_chars', v_manifest_chars,
      'report_bytes', v_manifest_bytes,
      'sha256', v_manifest_hash,
      'expected_sha256', v_manifest.total_sha256,
      'integrity_level', 'sha256_verified',
      'parts', v_manifest_parts,
      'report', v_manifest_report
    );
  END IF;

  -- Legacy batches have no manifest. Preserve the original sequence-only verification path.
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

COMMENT ON FUNCTION private.agent_report_batch_payload(uuid) IS
  'Internal helper for capability-checked report-batch RPCs; never exposed to anon or authenticated clients.';

COMMENT ON FUNCTION public.agent_get_active_report_batch(text, bigint) IS
  'Returns the authenticated current lease''s receiving or complete report manifest and saved part hashes after browser reload.';

COMMENT ON FUNCTION public.agent_start_or_resume_report_batch(text, bigint, uuid, integer, text, text, text, uuid) IS
  'Creates or resumes a server-owned manifest bound to the current authenticated task lease and immutable upload metadata.';

COMMENT ON FUNCTION public.agent_append_report_batch_part(text, bigint, uuid, integer, integer, text, uuid) IS
  'Atomically appends an immutable report event and server-calculated per-part checksum, with request and part-level idempotency.';

COMMENT ON FUNCTION public.agent_finalize_report_batch(text, bigint, uuid, uuid) IS
  'Verifies all expected report parts and hashes, then stores the ordered total SHA-256 before task submission.';

COMMENT ON FUNCTION public.agent_abandon_report_batch(text, bigint, uuid, uuid) IS
  'Abandons an unfinished upload manifest without deleting any report event evidence.';

COMMENT ON FUNCTION public.agent_update_task_status(text, text, text, bigint, uuid) IS
  'Submitted requires a complete SHA-256 verified report manifest bound to the same actor, connection and lease generation; accepted results must use the coordinator review RPC.';

RESET ROLE;

-- Close default PUBLIC execution while acting as the function owner.
SET ROLE agent_gateway_owner;

REVOKE ALL ON FUNCTION private.agent_report_batch_payload(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.agent_get_active_report_batch(text, bigint) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.agent_start_or_resume_report_batch(text, bigint, uuid, integer, text, text, text, uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.agent_append_report_batch_part(text, bigint, uuid, integer, integer, text, uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.agent_finalize_report_batch(text, bigint, uuid, uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.agent_abandon_report_batch(text, bigint, uuid, uuid) FROM PUBLIC, anon, service_role;

GRANT EXECUTE ON FUNCTION private.agent_report_batch_payload(uuid) TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION public.agent_get_active_report_batch(text, bigint) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_start_or_resume_report_batch(text, bigint, uuid, integer, text, text, text, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_append_report_batch_part(text, bigint, uuid, integer, integer, text, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_finalize_report_batch(text, bigint, uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_abandon_report_batch(text, bigint, uuid, uuid) TO authenticated, service_role;

RESET ROLE;
REVOKE CREATE ON SCHEMA private, public FROM agent_gateway_owner;
