-- P2 shared context snapshots: authenticated publication, immutable storage and dispatch binding.
-- Apply only to the Bridge sandbox after exact-head CI is green.

INSERT INTO private.agent_role_capabilities(role_key, capability)
VALUES ('coordinator', 'memory.snapshot.publish')
ON CONFLICT (role_key, capability) DO NOTHING;

DELETE FROM private.agent_role_capabilities
WHERE capability = 'memory.snapshot.publish'
  AND role_key <> 'coordinator';

-- Match the existing dispatch gateway ownership contract in isolated PostgreSQL.
GRANT USAGE ON SCHEMA private, public TO agent_gateway_owner;
GRANT CREATE ON SCHEMA public TO agent_gateway_owner;

SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION public.agent_publish_shared_context_snapshot(
  p_snapshot jsonb,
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
  v_source jsonb;
  v_content_utf8 text;
  v_content_json jsonb;
  v_content_sha256 text;
  v_checkpoint_no integer;
  v_event_id uuid := gen_random_uuid();
  v_now timestamptz := clock_timestamp();
  v_response jsonb;
  v_relation_count integer;
BEGIN
  v_actor := private.agent_require_capability('memory.snapshot.publish');
  IF v_actor->>'role_key' IS DISTINCT FROM 'coordinator' THEN
    RAISE EXCEPTION 'only the coordinator role may publish shared context snapshots'
      USING ERRCODE = '42501';
  END IF;
  v_connection_id := (v_actor->>'connection_id')::uuid;

  IF p_request_id IS NULL
     OR jsonb_typeof(p_snapshot) IS DISTINCT FROM 'object'
     OR p_snapshot->>'snapshot_version' IS DISTINCT FROM '1'
     OR jsonb_typeof(p_snapshot->'sources') IS DISTINCT FROM 'array'
     OR jsonb_typeof(p_snapshot->'content_utf8') IS DISTINCT FROM 'string'
     OR p_snapshot->>'source_checkpoint_no' IS NULL
     OR p_snapshot->>'source_checkpoint_no' !~ '^[1-9][0-9]{0,8}$' THEN
    RAISE EXCEPTION 'snapshot version, checkpoint, source list and content_utf8 are required'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(p_snapshot->'sources') < 3
     OR jsonb_array_length(p_snapshot->'sources') > 32 THEN
    RAISE EXCEPTION 'snapshot must cite between 3 and 32 canonical source records'
      USING ERRCODE = '22023';
  END IF;

  v_checkpoint_no := (p_snapshot->>'source_checkpoint_no')::integer;
  v_content_utf8 := p_snapshot->>'content_utf8';
  IF octet_length(v_content_utf8) < 2 OR octet_length(v_content_utf8) > 65536 THEN
    RAISE EXCEPTION 'snapshot content_utf8 must be between 2 and 65536 bytes'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_content_json := v_content_utf8::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'snapshot content_utf8 must contain a valid JSON object'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_content_json) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'snapshot content_utf8 must encode a JSON object'
      USING ERRCODE = '22023';
  END IF;

  FOR v_source IN SELECT value FROM jsonb_array_elements(p_snapshot->'sources')
  LOOP
    IF jsonb_typeof(v_source) IS DISTINCT FROM 'object'
       OR v_source->>'provider' IS DISTINCT FROM 'supabase'
       OR v_source->>'project_ref' IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
       OR v_source->>'schema' IS DISTINCT FROM 'private'
       OR v_source->>'relation' IS NULL
       OR v_source->>'relation' NOT IN (
         'project_memory',
         'agent_continuity_events',
         'agent_continuity_checkpoints',
         'agent_continuity_tasks'
       )
       OR nullif(btrim(v_source->>'record_key'), '') IS NULL
       OR length(v_source->>'record_key') > 256 THEN
      RAISE EXCEPTION 'snapshot source must identify an allowed canonical Coordinator record'
        USING ERRCODE = '22023';
    END IF;

    IF v_source ? 'source_event_id'
       AND (v_source->>'source_event_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'snapshot source_event_id must be a valid UUID'
        USING ERRCODE = '22023';
    END IF;
    IF v_source ? 'source_content_sha256'
       AND (v_source->>'source_content_sha256') !~ '^[0-9a-f]{64}$' THEN
      RAISE EXCEPTION 'snapshot source_content_sha256 must be lowercase SHA-256 hex'
        USING ERRCODE = '22023';
    END IF;
  END LOOP;

  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(p_snapshot->'sources') AS source(value)
  WHERE source.value->>'relation' IN (
    'project_memory',
    'agent_continuity_events',
    'agent_continuity_checkpoints'
  );
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'snapshot must cite canonical project memory, methodology/event and checkpoint records'
      USING ERRCODE = '22023';
  END IF;

  v_content_sha256 := encode(
    extensions.digest(convert_to(v_content_utf8, 'UTF8'), 'sha256'),
    'hex'
  );

  v_payload := jsonb_build_object(
    'snapshot', p_snapshot,
    'content_sha256', v_content_sha256
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id,
    p_request_id,
    'agent_publish_shared_context_snapshot',
    v_payload
  );
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  PERFORM set_config('scrapercreator.snapshot_publish_request_id', p_request_id::text, true);

  INSERT INTO private.agent_continuity_events (
    event_id,
    project_key,
    task_id,
    event_type,
    importance,
    summary,
    details,
    source_refs,
    tags,
    created_at
  )
  VALUES (
    v_event_id,
    'scrapercreator',
    NULL,
    'decision',
    'high',
    'Immutable shared context snapshot from canonical Coordinator memory',
    jsonb_build_object(
      'record_kind', 'shared_context_snapshot',
      'snapshot_version', 1,
      'snapshot_id', v_event_id,
      'captured_at', v_now,
      'source_checkpoint_no', v_checkpoint_no,
      'coordinator_project_ref', 'dqbutacrhqqdlvcaheuh',
      'provenance_kind', 'operator_attested',
      'publisher_agent_key', v_actor->>'agent_key',
      'publisher_principal_id', v_actor->>'principal_id',
      'publisher_connection_id', v_connection_id,
      'sources', p_snapshot->'sources',
      'content_utf8', v_content_utf8,
      'content_sha256', v_content_sha256
    ),
    jsonb_build_object(
      'coordinator_project_ref', 'dqbutacrhqqdlvcaheuh',
      'source_checkpoint_no', v_checkpoint_no,
      'provenance_kind', 'operator_attested',
      'published_by', v_actor->>'agent_key'
    ),
    ARRAY['shared_context_snapshot', 'scrapercreator', 'p2']::text[],
    v_now
  );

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
    payload_sha256,
    details,
    source_refs
  )
  VALUES (
    (v_actor->>'principal_id')::uuid,
    v_connection_id,
    v_actor->>'transport_kind',
    'agent_publish_shared_context_snapshot',
    'scrapercreator',
    NULL,
    p_request_id,
    'success',
    v_content_sha256,
    jsonb_build_object(
      'snapshot_event_id', v_event_id,
      'snapshot_version', 1,
      'source_checkpoint_no', v_checkpoint_no,
      'provenance_kind', 'operator_attested'
    ),
    jsonb_build_object(
      'coordinator_project_ref', 'dqbutacrhqqdlvcaheuh',
      'source_checkpoint_no', v_checkpoint_no,
      'snapshot_event_id', v_event_id
    )
  );

  v_response := jsonb_build_object(
    'published', true,
    'snapshot_event_id', v_event_id,
    'content_sha256', v_content_sha256,
    'source_checkpoint_no', v_checkpoint_no,
    'captured_at', v_now,
    'provenance_kind', 'operator_attested'
  );
  PERFORM private.agent_complete_write_request(v_connection_id, p_request_id, v_response);
  RETURN v_response;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_validate_shared_context_snapshot_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
  v_source jsonb;
  v_content text;
  v_content_json jsonb;
  v_relation_count integer;
  v_checkpoint_text text;
  v_publish_request_id text;
BEGIN
  IF NEW.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot' THEN
    RETURN NEW;
  END IF;

  v_actor := private.agent_require_capability('memory.snapshot.publish');
  v_publish_request_id := current_setting('scrapercreator.snapshot_publish_request_id', true);
  IF v_publish_request_id IS NULL
     OR v_publish_request_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     OR NOT EXISTS (
       SELECT 1
       FROM private.agent_write_requests AS request
       WHERE request.connection_id = (v_actor->>'connection_id')::uuid
         AND request.request_id = v_publish_request_id::uuid
         AND request.operation = 'agent_publish_shared_context_snapshot'
         AND request.status = 'pending'
     ) THEN
    RAISE EXCEPTION 'snapshot events must be inserted through the idempotent coordinator publication RPC'
      USING ERRCODE = '42501';
  END IF;
  v_checkpoint_text := NEW.details->>'source_checkpoint_no';
  v_content := NEW.details->>'content_utf8';

  IF v_actor->>'role_key' IS DISTINCT FROM 'coordinator'
     OR NEW.project_key IS DISTINCT FROM 'scrapercreator'
     OR NEW.task_id IS NOT NULL
     OR NEW.event_type IS DISTINCT FROM 'decision'
     OR NEW.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR NEW.details->>'snapshot_id' IS DISTINCT FROM NEW.event_id::text
     OR NEW.details->>'coordinator_project_ref' IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR NEW.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR NEW.details->>'publisher_agent_key' IS DISTINCT FROM v_actor->>'agent_key'
     OR NEW.details->>'publisher_principal_id' IS DISTINCT FROM v_actor->>'principal_id'
     OR NEW.details->>'publisher_connection_id' IS DISTINCT FROM v_actor->>'connection_id'
     OR NEW.source_refs->>'coordinator_project_ref' IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR NEW.source_refs->>'source_checkpoint_no' IS DISTINCT FROM v_checkpoint_text
     OR NEW.source_refs->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_checkpoint_text IS NULL
     OR v_checkpoint_text !~ '^[1-9][0-9]{0,8}$'
     OR v_content IS NULL
     OR octet_length(v_content) < 2
     OR octet_length(v_content) > 65536
     OR NEW.details->>'content_sha256' !~ '^[0-9a-f]{64}$'
     OR NEW.details->>'content_sha256' IS DISTINCT FROM
        encode(extensions.digest(convert_to(v_content, 'UTF8'), 'sha256'), 'hex')
     OR jsonb_typeof(NEW.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'shared context snapshot insert failed authenticated provenance or content verification'
      USING ERRCODE = '42501';
  END IF;

  BEGIN
    v_content_json := v_content::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'snapshot content_utf8 must be valid JSON'
      USING ERRCODE = '22023';
  END;
  IF jsonb_typeof(v_content_json) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'snapshot content_utf8 must encode a JSON object'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(NEW.details->'sources') < 3
     OR jsonb_array_length(NEW.details->'sources') > 32 THEN
    RAISE EXCEPTION 'snapshot source list must contain between 3 and 32 records'
      USING ERRCODE = '22023';
  END IF;

  FOR v_source IN SELECT value FROM jsonb_array_elements(NEW.details->'sources')
  LOOP
    IF jsonb_typeof(v_source) IS DISTINCT FROM 'object'
       OR v_source->>'provider' IS DISTINCT FROM 'supabase'
       OR v_source->>'project_ref' IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
       OR v_source->>'schema' IS DISTINCT FROM 'private'
       OR v_source->>'relation' IS NULL
       OR v_source->>'relation' NOT IN (
         'project_memory',
         'agent_continuity_events',
         'agent_continuity_checkpoints',
         'agent_continuity_tasks'
       )
       OR nullif(btrim(v_source->>'record_key'), '') IS NULL
       OR length(v_source->>'record_key') > 256 THEN
      RAISE EXCEPTION 'snapshot source must cite an allowed canonical Coordinator record'
        USING ERRCODE = '22023';
    END IF;
  END LOOP;

  SELECT count(DISTINCT source.value->>'relation')::integer
  INTO v_relation_count
  FROM jsonb_array_elements(NEW.details->'sources') AS source(value)
  WHERE source.value->>'relation' IN (
    'project_memory','agent_continuity_events','agent_continuity_checkpoints'
  );
  IF v_relation_count <> 3 THEN
    RAISE EXCEPTION 'snapshot must cite project memory, methodology/events and checkpoint records'
      USING ERRCODE = '22023';
  END IF;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.agent_validate_dispatched_context_snapshot()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_snapshot_id text;
  v_snapshot_sha text;
  v_spec_id text;
  v_checkpoint_text text;
  v_content text;
  v_expected_sha text;
  v_snapshot private.agent_continuity_events%ROWTYPE;
  v_spec private.agent_continuity_events%ROWTYPE;
BEGIN
  -- Historical tasks and fixtures that do not use the atomic dispatch RPC remain legacy.
  IF NOT (NEW.source_refs ? 'dispatched_by')
     AND NOT (NEW.source_refs ? 'dispatch_request_id') THEN
    RETURN NEW;
  END IF;

  IF NOT (NEW.source_refs ? 'dispatched_by')
     OR NOT (NEW.source_refs ? 'dispatch_request_id')
     OR NEW.status IS DISTINCT FROM 'queued'
     OR NEW.assigned_agent_key IS NULL THEN
    RAISE EXCEPTION 'new dispatch rows require assigned queued state and dispatch provenance'
      USING ERRCODE = '22023';
  END IF;

  v_snapshot_id := NEW.source_refs->>'shared_context_snapshot_event_id';
  v_snapshot_sha := NEW.source_refs->>'shared_context_snapshot_sha256';
  v_spec_id := NEW.source_refs->>'execution_spec_event_id';
  v_checkpoint_text := NEW.source_refs->>'source_checkpoint_no';

  IF v_snapshot_id IS NULL
     OR v_spec_id IS NULL
     OR v_snapshot_sha IS NULL
     OR v_checkpoint_text IS NULL
     OR v_snapshot_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR v_spec_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR v_snapshot_sha !~ '^[0-9a-f]{64}$'
     OR v_checkpoint_text !~ '^[1-9][0-9]{0,8}$'
     OR NEW.source_refs->>'coordinator_project_ref' IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh' THEN
    RAISE EXCEPTION 'dispatch requires valid snapshot, execution spec, digest, checkpoint and Coordinator source references'
      USING ERRCODE = '22023';
  END IF;

  SELECT *
  INTO v_snapshot
  FROM private.agent_continuity_events
  WHERE project_key = 'scrapercreator'
    AND event_id = v_snapshot_id::uuid;

  IF NOT FOUND
     OR v_snapshot.task_id IS NOT NULL
     OR v_snapshot.event_type IS DISTINCT FROM 'decision'
     OR v_snapshot.details->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_snapshot.details->>'snapshot_version' IS DISTINCT FROM '1'
     OR v_snapshot.details->>'snapshot_id' IS DISTINCT FROM v_snapshot_id
     OR v_snapshot.details->>'provenance_kind' IS DISTINCT FROM 'operator_attested'
     OR v_snapshot.details->>'coordinator_project_ref' IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR v_snapshot.details->>'source_checkpoint_no' IS DISTINCT FROM v_checkpoint_text
     OR v_snapshot.details->>'content_sha256' IS DISTINCT FROM v_snapshot_sha
     OR v_snapshot.source_refs->>'coordinator_project_ref' IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR v_snapshot.source_refs->>'source_checkpoint_no' IS DISTINCT FROM v_checkpoint_text
     OR jsonb_typeof(v_snapshot.details->'sources') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'dispatch snapshot event is missing, invalid or inconsistent with task provenance'
      USING ERRCODE = '22023';
  END IF;

  v_content := v_snapshot.details->>'content_utf8';
  IF v_content IS NULL
     OR encode(extensions.digest(convert_to(v_content, 'UTF8'), 'sha256'), 'hex') IS DISTINCT FROM v_snapshot_sha THEN
    RAISE EXCEPTION 'dispatch snapshot digest does not match exact stored UTF-8 content'
      USING ERRCODE = '22023';
  END IF;

  SELECT *
  INTO v_spec
  FROM private.agent_continuity_events
  WHERE project_key = 'scrapercreator'
    AND event_id = v_spec_id::uuid;

  IF NOT FOUND
     OR v_spec.task_id IS NOT NULL
     OR v_spec.event_type IS DISTINCT FROM 'decision'
     OR v_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_spec.details->>'spec_id' IS DISTINCT FROM NEW.task_id
     OR v_spec.details->>'operator_agent_key' IS DISTINCT FROM NEW.assigned_agent_key
     OR nullif(btrim(v_spec.details->>'full_task_prompt'), '') IS NULL
     OR jsonb_typeof(v_spec.details->'operator_instructions') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_spec.details->'operator_instructions') = 0
     OR v_spec.details->>'shared_context_snapshot_event_id' IS DISTINCT FROM v_snapshot_id
     OR v_spec.details->>'shared_context_snapshot_sha256' IS DISTINCT FROM v_snapshot_sha
     OR v_spec.details->>'coordinator_project_ref' IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR v_spec.details->>'source_checkpoint_no' IS DISTINCT FROM v_checkpoint_text
     OR v_spec.source_refs->>'shared_context_snapshot_event_id' IS DISTINCT FROM v_snapshot_id
     OR v_spec.source_refs->>'shared_context_snapshot_sha256' IS DISTINCT FROM v_snapshot_sha
     OR v_spec.source_refs->>'coordinator_project_ref' IS DISTINCT FROM 'dqbutacrhqqdlvcaheuh'
     OR v_spec.source_refs->>'source_checkpoint_no' IS DISTINCT FROM v_checkpoint_text THEN
    RAISE EXCEPTION 'execution specification is missing, invalid or not bound to this task, assignee and snapshot'
      USING ERRCODE = '22023';
  END IF;

  RETURN NEW;
END;
$function$;

RESET ROLE;

-- The gateway role owns the SECURITY DEFINER validator. Only the table owner may attach it.
SET ROLE agent_gateway_owner;
GRANT EXECUTE ON FUNCTION public.agent_validate_dispatched_context_snapshot() TO postgres;
GRANT EXECUTE ON FUNCTION public.agent_validate_shared_context_snapshot_insert() TO postgres;
REVOKE ALL ON FUNCTION public.agent_publish_shared_context_snapshot(jsonb, uuid) FROM PUBLIC, anon, service_role, authenticated;
GRANT EXECUTE ON FUNCTION public.agent_publish_shared_context_snapshot(jsonb, uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.agent_validate_dispatched_context_snapshot() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.agent_validate_shared_context_snapshot_insert() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_validate_dispatched_context_snapshot() TO postgres;
GRANT EXECUTE ON FUNCTION public.agent_validate_shared_context_snapshot_insert() TO postgres;
RESET ROLE;

CREATE OR REPLACE FUNCTION private.reject_shared_context_snapshot_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'private'
AS $function$
BEGIN
  IF OLD.details->>'record_kind' IN ('shared_context_snapshot','execution_spec')
     OR (TG_OP = 'UPDATE' AND NEW.details->>'record_kind' IN ('shared_context_snapshot','execution_spec')) THEN
    RAISE EXCEPTION 'shared context snapshot events are immutable; publish a new snapshot instead'
      USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS agent_context_snapshot_publish_guard
  ON private.agent_continuity_events;
CREATE TRIGGER agent_context_snapshot_publish_guard
  BEFORE INSERT ON private.agent_continuity_events
  FOR EACH ROW
  EXECUTE FUNCTION public.agent_validate_shared_context_snapshot_insert();

DROP TRIGGER IF EXISTS agent_context_snapshot_immutable
  ON private.agent_continuity_events;
CREATE TRIGGER agent_context_snapshot_immutable
  BEFORE UPDATE OR DELETE ON private.agent_continuity_events
  FOR EACH ROW
  EXECUTE FUNCTION private.reject_shared_context_snapshot_mutation();

DROP TRIGGER IF EXISTS agent_task_snapshot_binding
  ON private.agent_continuity_tasks;
CREATE TRIGGER agent_task_snapshot_binding
  BEFORE INSERT ON private.agent_continuity_tasks
  FOR EACH ROW
  EXECUTE FUNCTION public.agent_validate_dispatched_context_snapshot();
