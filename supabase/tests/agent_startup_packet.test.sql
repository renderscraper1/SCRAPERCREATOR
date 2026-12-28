-- LOCAL-ONLY database regression test.
-- Run with the Supabase local stack after applying local migrations:
--   supabase start
--   supabase test db
-- Never run this test against a linked or remote production project.
-- All fixture writes are enclosed in a transaction and rolled back.

BEGIN;

SELECT plan(1);

SELECT lives_ok($test$
DO $body$
DECLARE
  v_project_key text := 'test-superbrain-' || txid_current()::text;
  v_task_id text := 'SC-SUPERBRAIN-PACKET-TEST-' || txid_current()::text;
  v_other_task_id text := 'SC-SUPERBRAIN-OTHER-TEST-' || txid_current()::text;
  v_oversized_task_id text := 'SC-SUPERBRAIN-OVERSIZE-TEST-' || txid_current()::text;
  v_task_refs jsonb := jsonb_build_object(
    'main_sha', repeat('a', 40),
    'decision_event_id', '12345678-1234-1234-1234-123456789012'
  );
  v_event_refs jsonb := jsonb_build_object(
    'evidence_sha', repeat('b', 40),
    'origin_event_id', 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee'
  );
  v_packet jsonb;
  v_missing jsonb;
  v_before_state jsonb;
  v_after_state jsonb;
  v_before_tasks bigint;
  v_after_tasks bigint;
  v_before_events bigint;
  v_after_events bigint;
  v_before_checkpoints bigint;
  v_after_checkpoints bigint;
  v_is_stable "char";
  v_is_security_definer boolean;
  v_target_event_id uuid := gen_random_uuid();
  v_task_event_count integer;
  v_oversize_error_seen boolean := false;
BEGIN
  INSERT INTO private.agent_continuity_state(project_key, protocol_version, bootstrap_payload)
  VALUES (
    v_project_key,
    2,
    jsonb_build_object(
      'project_ref', 'test-project-ref',
      'last_verified', jsonb_build_object('merge_commit', repeat('c', 40))
    )
  );

  INSERT INTO private.agent_continuity_tasks(
    project_key, task_id, title, status, priority, objective,
    acceptance_gate, next_action, blocker, dependencies, source_refs
  )
  VALUES (
    v_project_key, v_task_id, 'Task-scoped startup packet fixture',
    'in_progress', 1, 'Return the exact assigned task without unrelated context.',
    'Preserve the complete SHA, UUID and acceptance gate without truncation.',
    'Run the isolated read-only packet test.',
    NULL, ARRAY['SC-SUPERBRAIN-DESIGN-TEST'], v_task_refs
  );

  INSERT INTO private.agent_continuity_tasks(
    project_key, task_id, title, status, priority, objective,
    acceptance_gate, next_action, source_refs
  )
  VALUES (
    v_project_key, v_other_task_id, 'Unrelated task fixture',
    'queued', 2, 'Must not leak into the selected task packet.',
    'Remain excluded.', 'No action.', '{}'::jsonb
  );

  INSERT INTO private.agent_continuity_tasks(
    project_key, task_id, title, status, priority, objective,
    acceptance_gate, next_action, source_refs
  )
  VALUES (
    v_project_key, v_oversized_task_id, 'Oversized task fixture',
    'queued', 3, repeat('x', 6000),
    'The packet must fail explicitly rather than truncate this task.',
    'Verify SQLSTATE 54000.', '{}'::jsonb
  );

  INSERT INTO private.agent_continuity_checkpoints(
    project_key, checkpoint_no, active_task_id, status, summary, next_action, source_refs
  )
  VALUES
    (v_project_key, 1, v_task_id, 'handoff',
     'Checkpoint belonging to the requested task.',
     'Continue the requested task.', v_event_refs),
    (v_project_key, 2, v_other_task_id, 'in_progress',
     'Newer checkpoint belonging to another task.',
     'Do not leak this checkpoint.', '{}'::jsonb);

  INSERT INTO private.agent_continuity_events(
    event_id, project_key, event_type, importance, summary, details, source_refs
  )
  VALUES (
    gen_random_uuid(),
    v_project_key, 'decision', 'critical',
    'Fixture strategic direction.',
    jsonb_build_object(
      'strategic_north_star', 'Multiple independent ChatGPT accounts share one operating brain.',
      'current_memory_infrastructure', jsonb_build_object('project_ref', 'test-project-ref')
    ),
    '{}'::jsonb
  );

  INSERT INTO private.agent_continuity_events(
    event_id, project_key, task_id, event_type, importance, summary, details, source_refs
  )
  VALUES (
    v_target_event_id, v_project_key, v_task_id, 'test_result', 'high',
    'Task-specific event fixture.',
    '{}'::jsonb, v_event_refs
  );

  INSERT INTO private.agent_continuity_events(
    project_key, task_id, event_type, importance, summary, details, source_refs
  )
  VALUES (
    v_project_key, v_other_task_id, 'decision', 'critical',
    'Unrelated critical event must not be returned.',
    '{}'::jsonb, '{}'::jsonb
  );

  SELECT to_jsonb(s) INTO v_before_state
  FROM private.agent_continuity_state AS s
  WHERE s.project_key = v_project_key;

  SELECT count(*) INTO v_before_tasks
  FROM private.agent_continuity_tasks WHERE project_key = v_project_key;
  SELECT count(*) INTO v_before_events
  FROM private.agent_continuity_events WHERE project_key = v_project_key;
  SELECT count(*) INTO v_before_checkpoints
  FROM private.agent_continuity_checkpoints WHERE project_key = v_project_key;

  v_packet := private.get_agent_startup_packet(v_project_key, v_task_id);

  IF v_packet->>'found' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'expected a found startup packet';
  END IF;
  IF octet_length(v_packet::text) > 4096 THEN
    RAISE EXCEPTION 'packet exceeded 4096 serialized bytes';
  END IF;
  IF v_packet->'task'->>'task_id' IS DISTINCT FROM v_task_id THEN
    RAISE EXCEPTION 'wrong task returned';
  END IF;
  IF v_packet->'task'->'source_refs' IS DISTINCT FROM v_task_refs THEN
    RAISE EXCEPTION 'task source_refs did not round-trip exactly';
  END IF;
  IF v_packet->>'project_ref' IS DISTINCT FROM 'test-project-ref' THEN
    RAISE EXCEPTION 'project_ref fallback failed';
  END IF;
  IF v_packet->>'north_star' IS DISTINCT FROM
    'Multiple independent ChatGPT accounts share one operating brain.' THEN
    RAISE EXCEPTION 'strategic north_star was not recovered';
  END IF;
  IF v_packet->'health'->>'last_verified_main_sha' IS DISTINCT FROM repeat('c', 40) THEN
    RAISE EXCEPTION 'last verified SHA did not round-trip exactly';
  END IF;
  IF v_packet->'latest_checkpoint'->>'active_task_id' IS DISTINCT FROM v_task_id
     OR v_packet->'latest_checkpoint'->'source_refs' IS DISTINCT FROM v_event_refs THEN
    RAISE EXCEPTION 'task-specific checkpoint or evidence was not returned exactly';
  END IF;
  IF jsonb_array_length(v_packet->'recent_events') <> 1 THEN
    RAISE EXCEPTION 'unrelated events leaked into the task packet';
  END IF;
  IF v_packet->'recent_events'->0->>'event_id' IS DISTINCT FROM v_target_event_id::text
     OR v_packet->'recent_events'->0->'source_refs' IS DISTINCT FROM v_event_refs THEN
    RAISE EXCEPTION 'event UUID/evidence did not round-trip exactly';
  END IF;
  IF v_packet ? 'active_task' OR v_packet ? 'open_tasks' THEN
    RAISE EXCEPTION 'legacy duplicate task arrays must not appear';
  END IF;

  SELECT count(*) INTO v_task_event_count
  FROM jsonb_array_elements(v_packet->'recent_events') AS items(item)
  WHERE item->>'event_id' <> v_target_event_id::text;
  IF v_task_event_count <> 0 THEN
    RAISE EXCEPTION 'task event filter included an unrelated event';
  END IF;

  v_missing := private.get_agent_startup_packet(v_project_key, v_other_task_id || '-missing');
  IF v_missing->>'found' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'missing task should return found=false';
  END IF;

  BEGIN
    PERFORM private.get_agent_startup_packet(v_project_key, v_oversized_task_id);
  EXCEPTION WHEN SQLSTATE '54000' THEN
    v_oversize_error_seen := true;
  END;
  IF NOT v_oversize_error_seen THEN
    RAISE EXCEPTION 'oversized packet must fail with SQLSTATE 54000 instead of truncating';
  END IF;

  SELECT to_jsonb(s) INTO v_after_state
  FROM private.agent_continuity_state AS s
  WHERE s.project_key = v_project_key;
  SELECT count(*) INTO v_after_tasks
  FROM private.agent_continuity_tasks WHERE project_key = v_project_key;
  SELECT count(*) INTO v_after_events
  FROM private.agent_continuity_events WHERE project_key = v_project_key;
  SELECT count(*) INTO v_after_checkpoints
  FROM private.agent_continuity_checkpoints WHERE project_key = v_project_key;

  IF v_before_state IS DISTINCT FROM v_after_state
     OR v_before_tasks <> v_after_tasks
     OR v_before_events <> v_after_events
     OR v_before_checkpoints <> v_after_checkpoints THEN
    RAISE EXCEPTION 'startup RPC changed continuity state or source records';
  END IF;

  SELECT p.provolatile, p.prosecdef
    INTO v_is_stable, v_is_security_definer
  FROM pg_catalog.pg_proc AS p
  WHERE p.oid = 'private.get_agent_startup_packet(text,text)'::regprocedure;

  IF v_is_stable IS DISTINCT FROM 's' OR v_is_security_definer IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'RPC must be STABLE and SECURITY INVOKER';
  END IF;
  IF has_function_privilege('anon', 'private.get_agent_startup_packet(text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.get_agent_startup_packet(text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'public roles must not execute the startup RPC';
  END IF;
  IF NOT has_function_privilege('service_role', 'private.get_agent_startup_packet(text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service_role must execute the startup RPC';
  END IF;
END;
$body$;
$test$, 'startup packet preserves scoped task data, stays read-only, and enforces size and ACL invariants');

SELECT * FROM finish();
ROLLBACK;
