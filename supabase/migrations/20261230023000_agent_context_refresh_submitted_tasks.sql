-- Context refresh for an existing submitted task.
-- This is a distinct operation from accepting or returning a report.
-- Apply only after the exact-head isolated PostgreSQL and preview checks pass.

SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION public.agent_refresh_submitted_task_context(
  p_task_id text,
  p_report_batch_id uuid,
  p_expected_updated_at timestamptz,
  p_snapshot_event_id uuid,
  p_snapshot_sha256 text,
  p_coordinator_project_ref text,
  p_source_checkpoint_no integer,
  p_artifact_id text,
  p_artifact_version text,
  p_artifact_sha256 text,
  p_artifact_bytes integer,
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
  v_latest_submit record;
  v_report private.agent_report_batches%ROWTYPE;
  v_report_evidence jsonb;
  v_old_spec private.agent_continuity_events%ROWTYPE;
  v_new_spec_details jsonb;
  v_root private.agent_continuity_events%ROWTYPE;
  v_chunk private.agent_continuity_events%ROWTYPE;
  v_chunk_ref jsonb;
  v_chunk_payload jsonb;
  v_manifest jsonb;
  v_root_content text;
  v_chunk_content text;
  v_document text := '';
  v_payload_text text;
  v_sources jsonb;
  v_relation_count integer;
  v_chunk_count integer;
  v_expected_index integer := 0;
  v_seen_event_ids text[] := ARRAY[]::text[];
  v_artifact_bytes integer;
  v_artifact_sha text;
  v_chunk_payload_sha text;
  v_chunk_payload_bytes integer;
  v_now timestamptz := clock_timestamp();
  v_reason text;
  v_old_spec_version integer;
  v_new_spec_event_id uuid := gen_random_uuid();
  v_refresh_event_id uuid := gen_random_uuid();
  v_response jsonb;
  v_history jsonb;
BEGIN
  v_actor := private.agent_require_capability('task.review.decide');
  IF v_actor->>'role_key' IS DISTINCT FROM 'coordinator' THEN
    RAISE EXCEPTION 'only the coordinator role may refresh submitted task context'
      USING ERRCODE = '42501';
  END IF;
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF nullif(btrim(p_task_id), '') IS NULL
     OR length(p_task_id) > 128
     OR p_report_batch_id IS NULL
     OR p_expected_updated_at IS NULL
     OR p_snapshot_event_id IS NULL
     OR p_snapshot_sha256 IS NULL
     OR p_snapshot_sha256 !~ '^[0-9a-f]{64}     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 IS NULL
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' IS NULL
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' IS NULL
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' IS NULL
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;
 THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;
 THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;
 THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;
 THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;

     OR p_coordinator_project_ref IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR p_source_checkpoint_no IS NULL
     OR p_source_checkpoint_no < 1
     OR nullif(btrim(p_artifact_id), '') IS NULL
     OR length(p_artifact_id) > 256
     OR nullif(btrim(p_artifact_version), '') IS NULL
     OR length(p_artifact_version) > 128
     OR p_artifact_sha256 !~ '^[0-9a-f]{64}$'
     OR p_artifact_bytes IS NULL
     OR p_artifact_bytes < 1
     OR p_artifact_bytes > 1000000
     OR nullif(btrim(p_reason), '') IS NULL
     OR length(p_reason) > 1500
     OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'task, exact submitted batch, snapshot reference, artifact integrity, reason and request ID are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := btrim(p_reason);
  v_payload := jsonb_build_object(
    'task_id', p_task_id,
    'report_batch_id', p_report_batch_id,
    'expected_updated_at', p_expected_updated_at,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_refresh_submitted_task_context',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT *
  INTO v_task
  FROM private.agent_continuity_tasks AS task
  WHERE task.project_key = 'scrapercreator'
    AND task.task_id = p_task_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can receive refreshed context'
      USING ERRCODE = '55000';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'task changed since the review queue was loaded; refresh the queue and retry'
      USING ERRCODE = '40001';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM private.agent_task_leases AS lease
    WHERE lease.project_key = 'scrapercreator'
      AND lease.task_id = p_task_id
      AND lease.released_at IS NULL
      AND lease.expires_at > v_now
  ) THEN
    RAISE EXCEPTION 'task still has an active lease; context refresh is refused'
      USING ERRCODE = '55000';
  END IF;

  -- Bind the current submitter, the latest submitted batch and its stored manifest.
  SELECT
    activity.created_at,
    activity.principal_id,
    activity.connection_id,
    activity.details,
    principal.agent_key,
    principal.status AS principal_status,
    connection.status AS connection_status
  INTO v_latest_submit
  FROM private.agent_activity_log AS activity
  JOIN private.agent_principals AS principal
    ON principal.principal_id = activity.principal_id
  JOIN private.agent_connections AS connection
    ON connection.connection_id = activity.connection_id
   AND connection.principal_id = activity.principal_id
  WHERE activity.project_key = 'scrapercreator'
    AND activity.task_id = p_task_id
    AND activity.action = 'agent_update_task_status'
    AND activity.outcome = 'success'
    AND activity.details->>'status' = 'submitted'
  ORDER BY activity.created_at DESC
  LIMIT 1;

  IF NOT FOUND
     OR v_latest_submit.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_task.assigned_agent_key IS DISTINCT FROM v_latest_submit.agent_key
     OR v_latest_submit.principal_status IS DISTINCT FROM 'active'
     OR v_latest_submit.connection_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'latest submitter, assignee or report batch no longer matches the task'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
  INTO v_report
  FROM private.agent_report_batches AS batch
  WHERE batch.project_key = 'scrapercreator'
    AND batch.task_id = p_task_id
    AND batch.batch_id = p_report_batch_id
  FOR SHARE;

  IF NOT FOUND
     OR v_report.status IS DISTINCT FROM 'submitted'
     OR v_report.principal_id IS DISTINCT FROM v_latest_submit.principal_id
     OR v_report.connection_id IS DISTINCT FROM v_latest_submit.connection_id
     OR v_report.part_count IS DISTINCT FROM v_report.expected_parts
     OR v_report.total_sha256 IS NULL THEN
    RAISE EXCEPTION 'the exact latest submitted report batch is not complete or attributable to its submitter'
      USING ERRCODE = '55000';
  END IF;

  v_report_evidence := private.agent_reconstruct_report_batch(p_task_id, p_report_batch_id);
  IF v_report_evidence->>'found' IS DISTINCT FROM 'true'
     OR v_report_evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report_evidence->>'sha256' IS DISTINCT FROM v_report.total_sha256 THEN
    RAISE EXCEPTION 'the latest report batch failed its stored SHA-256 reconstruction'
      USING ERRCODE = '22023';
  END IF;

  -- Read and verify the immutable root snapshot, including its authenticated publisher.
  SELECT *
  INTO v_root
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = p_snapshot_event_id;

  IF NOT FOUND
     OR v_root.task_id IS NOT NULL
     OR v_root.event_type IS DISTINCT FROM 'decision'
     OR v_root.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_root.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_root.details->>'snapshot_id' IS DISTINCT FROM p_snapshot_event_id::text
     OR v_root.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_root.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
     OR v_root.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
     OR v_root.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR v_root.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR v_root.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
     OR v_root.details->>'content_sha256' IS DISTINCT FROM p_snapshot_sha256 THEN
    RAISE EXCEPTION 'root context snapshot is missing or not bound to this authenticated coordinator'
      USING ERRCODE = '42501';
  END IF;

  v_root_content := v_root.details->>'content_utf8';
  IF v_root_content IS NULL
     OR encode(extensions.digest(convert_to(v_root_content, 'UTF8'), 'sha256'), 'hex')
          IS DISTINCT FROM p_snapshot_sha256
     OR jsonb_typeof(v_root.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context snapshot failed its exact content SHA-256 or source validation'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(v_root.details->'sources') < 3
     OR jsonb_array_length(v_root.details->'sources') > 32 THEN
    RAISE EXCEPTION 'root context snapshot has an invalid canonical source list'
      USING ERRCODE = '22023';
  END IF;
  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(v_root.details->'sources') AS source(value)
  WHERE source.value->>'provider' = 'supabase'
    AND source.value->>'project_ref' = p_coordinator_project_ref
    AND source.value->>'schema' = 'private'
    AND source.value->>'relation' IN (
      'project_memory','agent_continuity_events','agent_continuity_checkpoints'
    )
    AND nullif(btrim(source.value->>'record_key'), '') IS NOT NULL;
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'root context snapshot does not cite all required canonical Coordinator sources'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_manifest := v_root_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'root context content is not valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_manifest) IS DISTINCT FROM 'object'
     OR v_manifest->>'record_kind' IS DISTINCT FROM 'shared_context_manifest'
     OR v_manifest->>'manifest_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(v_manifest->'artifact') IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_manifest->'chunks') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'root context content is not a supported chunk manifest'
      USING ERRCODE = '22023';
  END IF;

  IF v_manifest->'artifact'->>'id' IS DISTINCT FROM p_artifact_id
     OR v_manifest->'artifact'->>'version' IS DISTINCT FROM p_artifact_version
     OR v_manifest->'artifact'->>'content_sha256' IS DISTINCT FROM p_artifact_sha256
     OR v_manifest->'artifact'->>'content_bytes' IS DISTINCT FROM p_artifact_bytes::text
     OR v_manifest->'artifact'->>'chunk_count' !~ '^[1-9][0-9]{0,2}$' THEN
    RAISE EXCEPTION 'manifest artifact metadata does not match the requested artifact identity and digest'
      USING ERRCODE = '22023';
  END IF;
  v_chunk_count := (v_manifest->'artifact'->>'chunk_count')::integer;
  IF v_chunk_count < 1 OR v_chunk_count > 32
     OR jsonb_array_length(v_manifest->'chunks') <> v_chunk_count THEN
    RAISE EXCEPTION 'manifest chunk count is invalid or incomplete'
      USING ERRCODE = '22023';
  END IF;

  FOR v_chunk_ref IN
    SELECT item.value
    FROM jsonb_array_elements(v_manifest->'chunks') WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_expected_index := v_expected_index + 1;
    IF jsonb_typeof(v_chunk_ref) IS DISTINCT FROM 'object'
       OR v_chunk_ref->>'chunk_index' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_index')::integer <> v_expected_index
       OR v_chunk_ref->>'chunk_count' !~ '^[1-9][0-9]{0,2}$'
       OR (v_chunk_ref->>'chunk_count')::integer <> v_chunk_count
       OR v_chunk_ref->>'event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR v_chunk_ref->>'snapshot_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_sha256' !~ '^[0-9a-f]{64}$'
       OR v_chunk_ref->>'payload_bytes' !~ '^[1-9][0-9]{0,8}$' THEN
      RAISE EXCEPTION 'manifest contains an invalid, missing or out-of-order chunk reference'
        USING ERRCODE = '22023';
    END IF;
    IF (v_chunk_ref->>'event_id') = ANY(v_seen_event_ids) THEN
      RAISE EXCEPTION 'manifest contains a duplicate chunk event ID'
        USING ERRCODE = '22023';
    END IF;
    v_seen_event_ids := array_append(v_seen_event_ids, v_chunk_ref->>'event_id');

    SELECT *
    INTO v_chunk
    FROM private.agent_continuity_events AS event
    WHERE event.project_key = 'scrapercreator'
      AND event.event_id = (v_chunk_ref->>'event_id')::uuid;

    IF NOT FOUND
       OR v_chunk.task_id IS NOT NULL
       OR v_chunk.event_type IS DISTINCT FROM 'decision'
       OR v_chunk.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
       OR v_chunk.details->>'snapshot_version' IS DISTINCT FROM '1'
       OR v_chunk.details->>'snapshot_id' IS DISTINCT FROM v_chunk.event_id::text
       OR v_chunk.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
       OR v_chunk.details->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.details->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.source_refs->>'coordinator_project_ref' IS DISTINCT FROM p_coordinator_project_ref
       OR v_chunk.source_refs->>'source_checkpoint_no' IS DISTINCT FROM p_source_checkpoint_no::text
       OR v_chunk.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
       OR v_chunk.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
       OR v_chunk.details->>'publisher_connection_id' IS DISTINCT FROM v_connection_id::text
       OR v_chunk.details->'sources' IS DISTINCT FROM v_root.details->'sources' THEN
      RAISE EXCEPTION 'a context chunk is missing or has a different coordinator publisher/source set'
        USING ERRCODE = '42501';
    END IF;

    v_chunk_content := v_chunk.details->>'content_utf8';
    IF v_chunk_content IS NULL
       OR v_chunk.details->>'content_sha256' IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256'
       OR encode(extensions.digest(convert_to(v_chunk_content, 'UTF8'), 'sha256'), 'hex')
            IS DISTINCT FROM v_chunk_ref->>'snapshot_sha256' THEN
      RAISE EXCEPTION 'a context chunk failed its immutable snapshot SHA-256 check'
        USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_chunk_payload := v_chunk_content::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'a context chunk does not contain valid JSON'
        USING ERRCODE = '22023';
    END;
    IF jsonb_typeof(v_chunk_payload) IS DISTINCT FROM 'object'
       OR v_chunk_payload->>'record_kind' IS DISTINCT FROM 'shared_context_chunk'
       OR v_chunk_payload->>'chunk_schema_version' IS DISTINCT FROM '1'
       OR v_chunk_payload->>'artifact_id' IS DISTINCT FROM p_artifact_id
       OR v_chunk_payload->>'artifact_version' IS DISTINCT FROM p_artifact_version
       OR v_chunk_payload->>'artifact_sha256' IS DISTINCT FROM p_artifact_sha256
       OR v_chunk_payload->>'artifact_bytes' IS DISTINCT FROM p_artifact_bytes::text
       OR v_chunk_payload->>'chunk_index' IS DISTINCT FROM v_expected_index::text
       OR v_chunk_payload->>'chunk_count' IS DISTINCT FROM v_chunk_count::text
       OR jsonb_typeof(v_chunk_payload->'payload_utf8') IS DISTINCT FROM 'string'
       OR v_chunk_payload->>'payload_sha256' IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload->>'payload_bytes' IS DISTINCT FROM v_chunk_ref->>'payload_bytes' THEN
      RAISE EXCEPTION 'a context chunk payload does not match its manifest metadata'
        USING ERRCODE = '22023';
    END IF;

    v_payload_text := v_chunk_payload->>'payload_utf8';
    v_chunk_payload_sha := encode(
      extensions.digest(convert_to(v_payload_text, 'UTF8'), 'sha256'),
      'hex'
    );
    v_chunk_payload_bytes := octet_length(v_payload_text);
    IF v_chunk_payload_sha IS DISTINCT FROM v_chunk_ref->>'payload_sha256'
       OR v_chunk_payload_bytes IS DISTINCT FROM (v_chunk_ref->>'payload_bytes')::integer THEN
      RAISE EXCEPTION 'a context chunk payload failed its UTF-8 byte count or SHA-256 check'
        USING ERRCODE = '22023';
    END IF;
    IF v_chunk_ref ? 'snapshot_bytes'
       AND (v_chunk_ref->>'snapshot_bytes')::integer IS DISTINCT FROM octet_length(v_chunk_content) THEN
      RAISE EXCEPTION 'a context chunk snapshot byte count does not match stored content'
        USING ERRCODE = '22023';
    END IF;

    v_document := v_document || v_payload_text;
  END LOOP;

  v_artifact_bytes := octet_length(v_document);
  v_artifact_sha := encode(
    extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'),
    'hex'
  );
  IF v_artifact_bytes IS DISTINCT FROM p_artifact_bytes
     OR v_artifact_sha IS DISTINCT FROM p_artifact_sha256 THEN
    RAISE EXCEPTION 'reconstructed document does not match the declared global UTF-8 bytes and SHA-256'
      USING ERRCODE = '22023';
  END IF;

  -- Validate the old immutable task specification before creating its next version.
  IF v_task.source_refs->>'execution_spec_event_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'task does not reference a valid previous execution specification'
      USING ERRCODE = '22023';
  END IF;
  SELECT *
  INTO v_old_spec
  FROM private.agent_continuity_events AS event
  WHERE event.project_key = 'scrapercreator'
    AND event.event_id = (v_task.source_refs->>'execution_spec_event_id')::uuid;

  IF NOT FOUND
     OR v_old_spec.task_id IS NOT NULL
     OR v_old_spec.event_type IS DISTINCT FROM 'decision'
     OR v_old_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_old_spec.details->>'spec_id' IS DISTINCT FROM p_task_id
     OR v_old_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR nullif(btrim(v_old_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_old_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_old_spec.details->'operator_instructions') = 0
     OR v_old_spec.details->>'version' !~ '^[1-9][0-9]{0,5}$' THEN
    RAISE EXCEPTION 'previous immutable execution specification does not match this task and assignee'
      USING ERRCODE = '22023';
  END IF;
  v_old_spec_version := (v_old_spec.details->>'version')::integer;

  v_new_spec_details := v_old_spec.details || jsonb_build_object(
    'version', v_old_spec_version + 1,
    'supersedes_execution_spec_event_id', v_old_spec.event_id,
    'shared_context_snapshot_event_id', p_snapshot_event_id,
    'shared_context_snapshot_sha256', p_snapshot_sha256,
    'coordinator_project_ref', p_coordinator_project_ref,
    'source_checkpoint_no', p_source_checkpoint_no,
    'context', COALESCE(v_old_spec.details->'context', '{}'::jsonb) || jsonb_build_object(
      'provenance_kind', 'operator_attested',
      'snapshot_event_id', p_snapshot_event_id,
      'snapshot_sha256', p_snapshot_sha256,
      'source_checkpoint_no', p_source_checkpoint_no,
      'coordinator_project_ref', p_coordinator_project_ref,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'report_batch_preserved_as_evidence', p_report_batch_id
    ),
    'operator_instructions', v_old_spec.details->'operator_instructions' ||
      jsonb_build_array(
        'Contexto actualizado: la consola Bridge verificó el manifiesto raíz y cada parte antes de copiar este prompt. Usá el documento UTF-8 íntegro adjunto al paquete; no reemplaces su contenido por resúmenes y verificá el SHA-256 global declarado. Mantené el alcance read-only indicado en esta tarea.'
      ),
    'full_task_prompt', (v_old_spec.details->>'full_task_prompt') ||
      E'\n\nCONTEXTO COMPARTIDO ACTUALIZADO — VERSIÓN ' || (v_old_spec_version + 1)::text ||
      E'\nManifiesto Bridge: ' || p_snapshot_event_id::text ||
      E'\nSHA-256 del manifiesto: ' || p_snapshot_sha256 ||
      E'\nDocumento: ' || p_artifact_id || ' · ' || p_artifact_version ||
      E'\nSHA-256 global del documento: ' || p_artifact_sha256 ||
      E'\nBytes UTF-8: ' || p_artifact_bytes::text ||
      E'\nCheckpoint Coordinator: ' || p_source_checkpoint_no::text ||
      E'\nEl contenido íntegro será reconstruido y adjuntado por FreeBridge después de verificar todas las partes.',
    'context_refresh', jsonb_build_object(
      'reason', v_reason,
      'refreshed_at', v_now,
      'preserved_report_batch_id', p_report_batch_id,
      'preserved_report_sha256', v_report.total_sha256
    )
  );

  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_new_spec_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Execution specification v' || (v_old_spec_version + 1)::text || ' with refreshed shared context for ' || p_task_id,
    v_new_spec_details,
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['execution_spec','context_refresh','scrapercreator']::text[],
    v_now
  );

  -- Dedicated audit event: the report batch remains submitted, untouched and unreviewed.
  INSERT INTO private.agent_continuity_events (
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs, tags, created_at
  )
  VALUES (
    v_refresh_event_id,
    'scrapercreator',
    p_task_id,
    'decision',
    'high',
    'Coordinator refreshed shared context and requeued the same task for ' || v_task.assigned_agent_key,
    jsonb_build_object(
      'operation', 'agent_refresh_submitted_task_context',
      'previous_status', 'submitted',
      'status', 'queued',
      'decision_about_report', 'none',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'submitter_agent_key', v_latest_submit.agent_key,
      'submitter_principal_id', v_latest_submit.principal_id,
      'reviewer_agent_key', v_actor->>'agent_key',
      'reviewer_principal_id', v_actor->>'principal_id',
      'reviewer_connection_id', v_connection_id,
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no,
      'artifact_id', p_artifact_id,
      'artifact_version', p_artifact_version,
      'artifact_sha256', p_artifact_sha256,
      'artifact_bytes', p_artifact_bytes,
      'reason', v_reason,
      'refreshed_at', v_now
    ),
    v_task.source_refs || jsonb_build_object(
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256,
      'coordinator_project_ref', p_coordinator_project_ref,
      'source_checkpoint_no', p_source_checkpoint_no
    ),
    ARRAY['context_refresh','task_requeued','report_preserved']::text[],
    v_now
  );

  v_history := CASE
    WHEN jsonb_typeof(v_task.metadata->'context_refresh_history') = 'array'
      THEN v_task.metadata->'context_refresh_history'
    ELSE '[]'::jsonb
  END;

  UPDATE private.agent_continuity_tasks
  SET status = 'queued',
      blocker = NULL,
      completed_at = NULL,
      assigned_agent_key = v_task.assigned_agent_key,
      next_action = 'Repetir la revisión read-only con la especificación v' ||
        (v_old_spec_version + 1)::text || ' y el contexto compartido íntegro verificado.',
      source_refs = v_task.source_refs || jsonb_build_object(
        'previous_execution_spec_event_id', v_old_spec.event_id,
        'execution_spec_event_id', v_new_spec_event_id,
        'shared_context_snapshot_event_id', p_snapshot_event_id,
        'shared_context_snapshot_sha256', p_snapshot_sha256,
        'coordinator_project_ref', p_coordinator_project_ref,
        'source_checkpoint_no', p_source_checkpoint_no,
        'context_refresh_event_id', v_refresh_event_id,
        'context_artifact_id', p_artifact_id,
        'context_artifact_version', p_artifact_version,
        'context_artifact_sha256', p_artifact_sha256,
        'context_artifact_bytes', p_artifact_bytes
      ),
      metadata = COALESCE(v_task.metadata, '{}'::jsonb) || jsonb_build_object(
        'context_refresh_history', v_history || jsonb_build_array(jsonb_build_object(
          'event_id', v_refresh_event_id,
          'previous_execution_spec_event_id', v_old_spec.event_id,
          'execution_spec_event_id', v_new_spec_event_id,
          'snapshot_event_id', p_snapshot_event_id,
          'snapshot_sha256', p_snapshot_sha256,
          'artifact_sha256', p_artifact_sha256,
          'preserved_report_batch_id', p_report_batch_id,
          'preserved_report_sha256', v_report.total_sha256,
          'reviewer_agent_key', v_actor->>'agent_key',
          'reviewer_principal_id', v_actor->>'principal_id',
          'reviewer_connection_id', v_connection_id,
          'reason', v_reason,
          'refreshed_at', v_now
        )),
        'latest_context_refresh_event_id', v_refresh_event_id
      ),
      updated_at = v_now
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  UPDATE private.agent_continuity_state
  SET last_event_id = v_refresh_event_id,
      updated_at = v_now
  WHERE project_key = 'scrapercreator';

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key, task_id,
    request_id, outcome, payload_sha256, details, source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_refresh_submitted_task_context',
    'scrapercreator',
    p_task_id,
    p_request_id,
    'success',
    p_artifact_sha256,
    jsonb_build_object(
      'status', 'queued',
      'report_batch_id', p_report_batch_id,
      'report_sha256', v_report.total_sha256,
      'report_batch_preservation', 'preserved_submitted_unreviewed',
      'previous_execution_spec_event_id', v_old_spec.event_id,
      'execution_spec_event_id', v_new_spec_event_id,
      'refresh_event_id', v_refresh_event_id
    ),
    v_task.source_refs || jsonb_build_object(
      'context_refresh_event_id', v_refresh_event_id,
      'shared_context_snapshot_event_id', p_snapshot_event_id,
      'shared_context_snapshot_sha256', p_snapshot_sha256
    )
  );

  v_response := jsonb_build_object(
    'refreshed', true,
    'task_id', p_task_id,
    'status', 'queued',
    'assigned_agent_key', v_task.assigned_agent_key,
    'previous_execution_spec_event_id', v_old_spec.event_id,
    'execution_spec_event_id', v_new_spec_event_id,
    'context_refresh_event_id', v_refresh_event_id,
    'snapshot_event_id', p_snapshot_event_id,
    'snapshot_sha256', p_snapshot_sha256,
    'artifact_id', p_artifact_id,
    'artifact_version', p_artifact_version,
    'artifact_sha256', p_artifact_sha256,
    'artifact_bytes', p_artifact_bytes,
    'preserved_report_batch_id', p_report_batch_id,
    'preserved_report_sha256', v_report.total_sha256,
    'report_batch_preservation', 'preserved_submitted_unreviewed'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_refresh_submitted_task_context(
  text, uuid, timestamptz, uuid, text, text, integer, text, text, text, integer, text, uuid
) TO authenticated;

RESET ROLE;
