-- Regression suite for safe context refresh of existing submitted tasks.
-- All fixture data is rolled back; this never touches a live Bridge project.
BEGIN;

INSERT INTO auth.users(id) VALUES
  ('73000000-0000-4000-8000-000000000001'),
  ('73000000-0000-4000-8000-000000000002');

GRANT USAGE ON SCHEMA extensions TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION extensions.digest(bytea, text) TO authenticated, service_role;

SET LOCAL ROLE service_role;
INSERT INTO private.agent_principals(agent_key, display_name, role_key)
VALUES
  ('context-refresh-qa-coordinator', 'Context Refresh QA Coordinator', 'coordinator'),
  ('context-refresh-qa-worker', 'Context Refresh QA Worker', 'worker');

INSERT INTO private.agent_connections(
  principal_id, auth_user_id, transport_kind, claimed_account_label
)
SELECT principal.principal_id, fixture.auth_user_id, 'human_operator', fixture.label
FROM (VALUES
  ('context-refresh-qa-coordinator', '73000000-0000-4000-8000-000000000001'::uuid, 'Context Refresh QA Coordinator'),
  ('context-refresh-qa-worker', '73000000-0000-4000-8000-000000000002'::uuid, 'Context Refresh QA Worker')
) AS fixture(agent_key, auth_user_id, label)
JOIN private.agent_principals AS principal ON principal.agent_key = fixture.agent_key;

INSERT INTO private.agent_continuity_state(project_key)
VALUES ('scrapercreator')
ON CONFLICT (project_key) DO NOTHING;

RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '73000000-0000-4000-8000-000000000001', true);

-- Publish two immutable chunks and their manifest through the existing authenticated publisher.
DO $publish_fixture$
DECLARE
  v_sources jsonb := jsonb_build_array(
    jsonb_build_object(
      'provider','supabase','project_ref','dqbutacrhqqdlvcaheuh','schema','private',
      'relation','project_memory','record_key','scrapercreator'
    ),
    jsonb_build_object(
      'provider','supabase','project_ref','dqbutacrhqqdlvcaheuh','schema','private',
      'relation','agent_continuity_events','record_key','test-methodology-event',
      'source_event_id','11111111-1111-4111-8111-111111111111'
    ),
    jsonb_build_object(
      'provider','supabase','project_ref','dqbutacrhqqdlvcaheuh','schema','private',
      'relation','agent_continuity_checkpoints','record_key','208'
    )
  );
  v_document text := 'Context refresh integrity fixture — áéí 🧉 — full document.';
  v_left text := 'Context refresh integrity fixture — áéí ';
  v_right text := '🧉 — full document.';
  v_artifact_sha text;
  v_artifact_bytes integer;
  v_payload_one jsonb;
  v_payload_two jsonb;
  v_payload_one_text text;
  v_payload_two_text text;
  v_payload_one_sha text;
  v_payload_two_sha text;
  v_event_one jsonb;
  v_event_two jsonb;
  v_manifest jsonb;
  v_root jsonb;
BEGIN
  v_artifact_sha := encode(extensions.digest(convert_to(v_document, 'UTF8'), 'sha256'), 'hex');
  v_artifact_bytes := octet_length(v_document);

  v_payload_one := jsonb_build_object(
    'record_kind','shared_context_chunk','chunk_schema_version',1,
    'artifact_id','CONTEXT-REFRESH-QA','artifact_version','1.0.0-test',
    'artifact_sha256',v_artifact_sha,'artifact_bytes',v_artifact_bytes,
    'chunk_index',1,'chunk_count',2,'payload_sha256',
      encode(extensions.digest(convert_to(v_left,'UTF8'),'sha256'),'hex'),
    'payload_bytes',octet_length(v_left),'payload_utf8',v_left
  );
  v_payload_two := jsonb_build_object(
    'record_kind','shared_context_chunk','chunk_schema_version',1,
    'artifact_id','CONTEXT-REFRESH-QA','artifact_version','1.0.0-test',
    'artifact_sha256',v_artifact_sha,'artifact_bytes',v_artifact_bytes,
    'chunk_index',2,'chunk_count',2,'payload_sha256',
      encode(extensions.digest(convert_to(v_right,'UTF8'),'sha256'),'hex'),
    'payload_bytes',octet_length(v_right),'payload_utf8',v_right
  );
  v_payload_one_text := v_payload_one::text;
  v_payload_two_text := v_payload_two::text;
  v_payload_one_sha := encode(extensions.digest(convert_to(v_payload_one_text,'UTF8'),'sha256'),'hex');
  v_payload_two_sha := encode(extensions.digest(convert_to(v_payload_two_text,'UTF8'),'sha256'),'hex');

  v_event_one := public.agent_publish_shared_context_snapshot(
    jsonb_build_object(
      'snapshot_version',1,'source_checkpoint_no',208,'sources',v_sources,
      'content_utf8',v_payload_one_text
    ),
    '73000000-0000-4000-8000-000000000011'
  );
  v_event_two := public.agent_publish_shared_context_snapshot(
    jsonb_build_object(
      'snapshot_version',1,'source_checkpoint_no',208,'sources',v_sources,
      'content_utf8',v_payload_two_text
    ),
    '73000000-0000-4000-8000-000000000012'
  );

  v_manifest := jsonb_build_object(
    'record_kind','shared_context_manifest',
    'manifest_version',1,
    'artifact',jsonb_build_object(
      'id','CONTEXT-REFRESH-QA','version','1.0.0-test',
      'content_sha256',v_artifact_sha,'content_bytes',v_artifact_bytes,'chunk_count',2
    ),
    'chunks',jsonb_build_array(
      jsonb_build_object(
        'chunk_index',1,'chunk_count',2,
        'event_id',v_event_one->>'snapshot_event_id',
        'snapshot_sha256',v_event_one->>'content_sha256',
        'snapshot_bytes',octet_length(v_payload_one_text),
        'payload_sha256',v_payload_one->>'payload_sha256',
        'payload_bytes',octet_length(v_left)
      ),
      jsonb_build_object(
        'chunk_index',2,'chunk_count',2,
        'event_id',v_event_two->>'snapshot_event_id',
        'snapshot_sha256',v_event_two->>'content_sha256',
        'snapshot_bytes',octet_length(v_payload_two_text),
        'payload_sha256',v_payload_two->>'payload_sha256',
        'payload_bytes',octet_length(v_right)
      )
    )
  );
  v_root := public.agent_publish_shared_context_snapshot(
    jsonb_build_object(
      'snapshot_version',1,'source_checkpoint_no',208,'sources',v_sources,
      'content_utf8',v_manifest::text
    ),
    '73000000-0000-4000-8000-000000000013'
  );

  PERFORM set_config('test.context_refresh.snapshot_event_id',v_root->>'snapshot_event_id',true);
  PERFORM set_config('test.context_refresh.snapshot_sha256',v_root->>'content_sha256',true);
  PERFORM set_config('test.context_refresh.artifact_sha256',v_artifact_sha,true);
  PERFORM set_config('test.context_refresh.artifact_bytes',v_artifact_bytes::text,true);
  PERFORM set_config('test.context_refresh.report_sha256',
    encode(extensions.digest(convert_to('QA report: partial review, context needed.','UTF8'),'sha256'),'hex'),true);
END;
$publish_fixture$;

RESET ROLE;

-- The test connection owns the disposable schema; seed immutable report evidence as that owner.
DO $task_fixture$
DECLARE
  v_task_id constant text := 'CONTEXT-REFRESH-QA-TASK';
  v_spec_id uuid := '74000000-0000-4000-8000-000000000001';
  v_batch_id uuid := '74000000-0000-4000-8000-000000000002';
  v_report_event_id uuid := '74000000-0000-4000-8000-000000000003';
  v_report text := 'QA report: partial review, context needed.';
  v_report_sha text;
  v_updated timestamptz := '2026-12-30 10:00:00+00';
  v_worker private.agent_principals%ROWTYPE;
  v_worker_connection private.agent_connections%ROWTYPE;
BEGIN
  SELECT * INTO v_worker
  FROM private.agent_principals
  WHERE agent_key='context-refresh-qa-worker';
  SELECT * INTO v_worker_connection
  FROM private.agent_connections
  WHERE principal_id=v_worker.principal_id AND status='active'
  ORDER BY created_at DESC LIMIT 1;

  v_report_sha := encode(extensions.digest(convert_to(v_report,'UTF8'),'sha256'),'hex');

  INSERT INTO private.agent_continuity_events(
    event_id,project_key,task_id,event_type,importance,summary,details,source_refs,tags
  ) VALUES (
    v_spec_id,'scrapercreator',NULL,'decision','high',
    'Original immutable execution spec for context refresh QA',
    jsonb_build_object(
      'record_kind','execution_spec','spec_id',v_task_id,'version',1,
      'title','Context refresh QA task',
      'objective','Validate preservation of submitted work during context refresh.',
      'acceptance_gate',jsonb_build_array('Verify the refreshed context.'),
      'operator_agent_key',v_worker.agent_key,
      'operator_instructions',jsonb_build_array('Review the shared protocol.'),
      'full_task_prompt','Original QA execution prompt.',
      'shared_context_snapshot_event_id','75000000-0000-4000-8000-000000000001',
      'shared_context_snapshot_sha256',repeat('a',64),
      'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
      'source_checkpoint_no',203
    ),
    jsonb_build_object('legacy_spec',true),
    ARRAY['execution_spec','qa']::text[]
  );

  INSERT INTO private.agent_continuity_tasks(
    project_key,task_id,title,status,priority,objective,acceptance_gate,next_action,
    dependencies,source_refs,metadata,assigned_agent_key,created_at,updated_at
  ) VALUES (
    'scrapercreator',v_task_id,'Context refresh QA task','submitted',2,
    'Validate preservation of submitted work during context refresh.',
    'Verify the refreshed context.','Await coordinator review.',ARRAY[]::text[],
    jsonb_build_object('execution_spec_event_id',v_spec_id),
    jsonb_build_object('review',jsonb_build_object('decision','previously_returned','reason','historical record')),
    v_worker.agent_key,v_updated,v_updated
  );

  INSERT INTO private.agent_report_batches(
    batch_id,project_key,task_id,principal_id,connection_id,lease_generation,
    expected_parts,summary,next_action,target_status,status,part_count,total_bytes,
    total_chars,total_sha256,created_at,updated_at,completed_at,submitted_at
  ) VALUES (
    v_batch_id,'scrapercreator',v_task_id,v_worker.principal_id,v_worker_connection.connection_id,
    7,1,'Partial technical review','Need complete context','submitted','submitted',1,
    octet_length(v_report),char_length(v_report),v_report_sha,
    '2026-12-30 10:01:00+00','2026-12-30 10:01:00+00',
    '2026-12-30 10:01:00+00','2026-12-30 10:01:00+00'
  );

  INSERT INTO private.agent_continuity_events(
    event_id,project_key,task_id,event_type,importance,summary,details,source_refs,tags
  ) VALUES (
    v_report_event_id,'scrapercreator',v_task_id,'progress','normal',
    'QA report part 1',
    jsonb_build_object(
      'report_batch_id',v_batch_id,'report_part',1,'report_parts_total',1,
      'report',v_report,'report_sha256',v_report_sha
    ),
    jsonb_build_object('report_batch_id',v_batch_id),
    ARRAY['report_chunk','qa']::text[]
  );

  INSERT INTO private.agent_report_batch_parts(
    batch_id,part_number,parts_total,event_id,part_bytes,part_sha256
  ) VALUES (
    v_batch_id,1,1,v_report_event_id,octet_length(v_report),v_report_sha
  );

  INSERT INTO private.agent_activity_log(
    principal_id,connection_id,transport_kind,action,project_key,task_id,
    request_id,outcome,details,source_refs,created_at
  ) VALUES (
    v_worker.principal_id,v_worker_connection.connection_id,'human_operator',
    'agent_update_task_status','scrapercreator',v_task_id,
    '74000000-0000-4000-8000-000000000004','success',
    jsonb_build_object('status','submitted','report_batch_id',v_batch_id),
    jsonb_build_object('report_batch_id',v_batch_id,'report_sha256',v_report_sha),
    '2026-12-30 10:02:00+00'
  );

  PERFORM set_config('test.context_refresh.task_id',v_task_id,true);
  PERFORM set_config('test.context_refresh.spec_id',v_spec_id::text,true);
  PERFORM set_config('test.context_refresh.batch_id',v_batch_id::text,true);
  PERFORM set_config('test.context_refresh.task_updated_at',v_updated::text,true);
  PERFORM set_config('test.context_refresh.worker_agent_key',v_worker.agent_key,true);
  PERFORM set_config('test.context_refresh.original_metadata',
    '{"decision":"previously_returned","reason":"historical record"}',true);
END;
$task_fixture$;

RESET ROLE;

-- A worker cannot call the coordinator-only refresh RPC, even though EXECUTE is granted
-- to authenticated sessions generally.
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '73000000-0000-4000-8000-000000000002', true);
DO $worker_denied$
BEGIN
  BEGIN
    PERFORM public.agent_refresh_submitted_task_context(
      current_setting('test.context_refresh.task_id'),
      current_setting('test.context_refresh.batch_id')::uuid,
      current_setting('test.context_refresh.task_updated_at')::timestamptz,
      current_setting('test.context_refresh.snapshot_event_id')::uuid,
      current_setting('test.context_refresh.snapshot_sha256'),
      'dqbutacrhqqdlvcaheuh',208,'CONTEXT-REFRESH-QA','1.0.0-test',
      current_setting('test.context_refresh.artifact_sha256'),
      current_setting('test.context_refresh.artifact_bytes')::integer,
      'QA reason','74000000-0000-4000-8000-000000000005'
    );
    RAISE EXCEPTION 'worker executed the coordinator-only context refresh RPC';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
END;
$worker_denied$;

SELECT set_config('request.jwt.claim.sub', '73000000-0000-4000-8000-000000000001', true);

-- Wrong report batch and stale updated_at must fail closed without moving the task.
DO $invalid_requests$
BEGIN
  BEGIN
    PERFORM public.agent_refresh_submitted_task_context(
      current_setting('test.context_refresh.task_id'),
      '74000000-0000-4000-8000-000000000099',
      current_setting('test.context_refresh.task_updated_at')::timestamptz,
      current_setting('test.context_refresh.snapshot_event_id')::uuid,
      current_setting('test.context_refresh.snapshot_sha256'),
      'dqbutacrhqqdlvcaheuh',208,'CONTEXT-REFRESH-QA','1.0.0-test',
      current_setting('test.context_refresh.artifact_sha256'),
      current_setting('test.context_refresh.artifact_bytes')::integer,
      'Wrong batch must not change task','74000000-0000-4000-8000-000000000006'
    );
    RAISE EXCEPTION 'context refresh accepted a report batch that was not the latest submitted batch';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_refresh_submitted_task_context(
      current_setting('test.context_refresh.task_id'),
      current_setting('test.context_refresh.batch_id')::uuid,
      '2026-12-30 09:00:00+00'::timestamptz,
      current_setting('test.context_refresh.snapshot_event_id')::uuid,
      current_setting('test.context_refresh.snapshot_sha256'),
      'dqbutacrhqqdlvcaheuh',208,'CONTEXT-REFRESH-QA','1.0.0-test',
      current_setting('test.context_refresh.artifact_sha256'),
      current_setting('test.context_refresh.artifact_bytes')::integer,
      'Stale task version must not change task','74000000-0000-4000-8000-000000000007'
    );
    RAISE EXCEPTION 'context refresh accepted a stale task version';
  EXCEPTION WHEN SQLSTATE '40001' THEN
    NULL;
  END;
END;
$invalid_requests$;

DO $refresh_call$
DECLARE
  v_result jsonb;
  v_replay jsonb;
  v_reason constant text := 'La revisión anterior fue parcial: ahora se comparte el contrato Draft completo con su digest y referencias verificadas.';
BEGIN
  v_result := public.agent_refresh_submitted_task_context(
    current_setting('test.context_refresh.task_id'),
    current_setting('test.context_refresh.batch_id')::uuid,
    current_setting('test.context_refresh.task_updated_at')::timestamptz,
    current_setting('test.context_refresh.snapshot_event_id')::uuid,
    current_setting('test.context_refresh.snapshot_sha256'),
    'dqbutacrhqqdlvcaheuh',208,'CONTEXT-REFRESH-QA','1.0.0-test',
    current_setting('test.context_refresh.artifact_sha256'),
    current_setting('test.context_refresh.artifact_bytes')::integer,
    v_reason,'74000000-0000-4000-8000-000000000008'
  );

  IF v_result->>'refreshed' IS DISTINCT FROM 'true'
     OR v_result->>'status' IS DISTINCT FROM 'queued'
     OR v_result->>'report_batch_preservation' IS DISTINCT FROM 'preserved_submitted_unreviewed'
     OR v_result->>'preserved_report_batch_id' IS DISTINCT FROM current_setting('test.context_refresh.batch_id') THEN
    RAISE EXCEPTION 'context refresh response did not describe a preserved, queued task: %',v_result;
  END IF;

  v_replay := public.agent_refresh_submitted_task_context(
    current_setting('test.context_refresh.task_id'),
    current_setting('test.context_refresh.batch_id')::uuid,
    current_setting('test.context_refresh.task_updated_at')::timestamptz,
    current_setting('test.context_refresh.snapshot_event_id')::uuid,
    current_setting('test.context_refresh.snapshot_sha256'),
    'dqbutacrhqqdlvcaheuh',208,'CONTEXT-REFRESH-QA','1.0.0-test',
    current_setting('test.context_refresh.artifact_sha256'),
    current_setting('test.context_refresh.artifact_bytes')::integer,
    v_reason,'74000000-0000-4000-8000-000000000008'
  );
  IF v_replay IS DISTINCT FROM v_result THEN
    RAISE EXCEPTION 'same request ID and payload did not replay the exact original refresh result';
  END IF;

  PERFORM set_config('test.context_refresh.refresh_result',v_result::text,true);
END;
$refresh_call$;

-- The RPC itself is exercised as authenticated. Switch back to the disposable
-- database owner only for assertions against private implementation tables.
RESET ROLE;

DO $refresh_verify$
DECLARE
  v_result jsonb := current_setting('test.context_refresh.refresh_result')::jsonb;
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_old_spec private.agent_continuity_events%ROWTYPE;
  v_new_spec private.agent_continuity_events%ROWTYPE;
  v_batch private.agent_report_batches%ROWTYPE;
  v_batch_parts integer;
  v_report_events integer;
  v_activity_count integer;
BEGIN
  SELECT * INTO v_task
  FROM private.agent_continuity_tasks
  WHERE project_key='scrapercreator'
    AND task_id=current_setting('test.context_refresh.task_id');
  SELECT * INTO v_old_spec
  FROM private.agent_continuity_events
  WHERE event_id=current_setting('test.context_refresh.spec_id')::uuid;
  SELECT * INTO v_new_spec
  FROM private.agent_continuity_events
  WHERE event_id=(v_result->>'execution_spec_event_id')::uuid;
  SELECT * INTO v_batch
  FROM private.agent_report_batches
  WHERE batch_id=current_setting('test.context_refresh.batch_id')::uuid;

  IF v_task.status IS DISTINCT FROM 'queued'
     OR v_task.assigned_agent_key IS DISTINCT FROM current_setting('test.context_refresh.worker_agent_key')
     OR v_task.source_refs->>'previous_execution_spec_event_id' IS DISTINCT FROM current_setting('test.context_refresh.spec_id')
     OR v_task.source_refs->>'execution_spec_event_id' IS DISTINCT FROM v_result->>'execution_spec_event_id'
     OR v_task.source_refs->>'shared_context_snapshot_event_id' IS DISTINCT FROM current_setting('test.context_refresh.snapshot_event_id')
     OR v_task.metadata->'review' IS DISTINCT FROM current_setting('test.context_refresh.original_metadata')::jsonb
     OR COALESCE(jsonb_array_length(v_task.metadata->'context_refresh_history'),0) <> 1 THEN
    RAISE EXCEPTION 'task preservation assertions failed: %', jsonb_build_object(
      'status_ok', v_task.status IS NOT DISTINCT FROM 'queued',
      'assignee_ok', v_task.assigned_agent_key IS NOT DISTINCT FROM current_setting('test.context_refresh.worker_agent_key'),
      'previous_spec_ok', v_task.source_refs->>'previous_execution_spec_event_id' IS NOT DISTINCT FROM current_setting('test.context_refresh.spec_id'),
      'new_spec_ok', v_task.source_refs->>'execution_spec_event_id' IS NOT DISTINCT FROM v_result->>'execution_spec_event_id',
      'new_spec_ref', v_task.source_refs->>'execution_spec_event_id',
      'result_spec_ref', v_result->>'execution_spec_event_id',
      'snapshot_ok', v_task.source_refs->>'shared_context_snapshot_event_id' IS NOT DISTINCT FROM current_setting('test.context_refresh.snapshot_event_id'),
      'review_ok', v_task.metadata->'review' IS NOT DISTINCT FROM current_setting('test.context_refresh.original_metadata')::jsonb,
      'review_actual', v_task.metadata->'review',
      'review_expected', current_setting('test.context_refresh.original_metadata')::jsonb,
      'history_count', COALESCE(jsonb_array_length(v_task.metadata->'context_refresh_history'),0)
    );
  END IF;

  IF v_old_spec.details->>'version' IS DISTINCT FROM '1'
     OR v_old_spec.details->>'full_task_prompt' IS DISTINCT FROM 'Original QA execution prompt.' THEN
    RAISE EXCEPTION 'previous immutable execution specification was changed';
  END IF;

  IF v_new_spec.details->>'record_kind' IS DISTINCT FROM 'execution_spec'
     OR v_new_spec.details->>'version' IS DISTINCT FROM '2'
     OR v_new_spec.details->>'supersedes_execution_spec_event_id' IS DISTINCT FROM current_setting('test.context_refresh.spec_id')
     OR v_new_spec.details->>'shared_context_snapshot_event_id' IS DISTINCT FROM current_setting('test.context_refresh.snapshot_event_id')
     OR v_new_spec.details->>'shared_context_snapshot_sha256' IS DISTINCT FROM current_setting('test.context_refresh.snapshot_sha256')
     OR v_new_spec.details->>'operator_agent_key' IS DISTINCT FROM v_task.assigned_agent_key
     OR v_new_spec.details->'operator_instructions' IS NULL THEN
    RAISE EXCEPTION 'new immutable execution spec was not linked to the refreshed context: %',v_new_spec.details;
  END IF;

  IF v_batch.status IS DISTINCT FROM 'submitted'
     OR v_batch.total_sha256 IS DISTINCT FROM current_setting('test.context_refresh.report_sha256')
     OR v_batch.part_count <> 1 THEN
    RAISE EXCEPTION 'original report batch was modified or lost';
  END IF;

  SELECT count(*) INTO v_batch_parts
  FROM private.agent_report_batch_parts
  WHERE batch_id=current_setting('test.context_refresh.batch_id')::uuid;
  SELECT count(*) INTO v_report_events
  FROM private.agent_continuity_events
  WHERE task_id=current_setting('test.context_refresh.task_id')
    AND tags @> ARRAY['report_chunk']::text[];
  SELECT count(*) INTO v_activity_count
  FROM private.agent_activity_log
  WHERE action='agent_refresh_submitted_task_context'
    AND request_id='74000000-0000-4000-8000-000000000008'
    AND outcome='success';

  IF v_batch_parts <> 1 OR v_report_events <> 1 OR v_activity_count <> 1 THEN
    RAISE EXCEPTION 'report evidence or coordinator activity log was not preserved/recorded';
  END IF;
  IF EXISTS (
    SELECT 1 FROM private.agent_task_leases
    WHERE task_id=current_setting('test.context_refresh.task_id')
      AND released_at IS NULL
  ) THEN
    RAISE EXCEPTION 'context refresh created or altered a task lease';
  END IF;
END;
$refresh_verify$;

DO $acl$
BEGIN
  IF has_function_privilege('anon',
    'public.agent_refresh_submitted_task_context(text,uuid,timestamp with time zone,uuid,text,text,integer,text,text,text,integer,text,uuid)',
    'EXECUTE')
     OR has_function_privilege('service_role',
    'public.agent_refresh_submitted_task_context(text,uuid,timestamp with time zone,uuid,text,text,integer,text,text,text,integer,text,uuid)',
    'EXECUTE') THEN
    RAISE EXCEPTION 'anon or service_role must not execute the context refresh RPC';
  END IF;
  IF has_function_privilege('authenticated',
    'public.agent_refresh_submitted_task_context(text,uuid,timestamp with time zone,uuid,text,text,integer,text,text,text,integer,text,uuid)',
    'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'authenticated coordinator must be able to execute the context refresh RPC';
  END IF;
  IF has_schema_privilege('agent_gateway_owner', 'public', 'CREATE') THEN
    RAISE EXCEPTION 'agent_gateway_owner must not retain CREATE on schema public';
  END IF;
END;
$acl$;

RESET ROLE;
ROLLBACK;
SELECT 'PASS: coordinator-only context refresh revalidates manifest/chunks and latest report, preserves submitted evidence/history, requeues same assignee, uses immutable execution spec v2 and exact idempotent replay' AS result;
