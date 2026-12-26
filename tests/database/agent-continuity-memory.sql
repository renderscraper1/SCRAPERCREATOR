-- Isolated regression for the SCRAPERCREATOR agent continuity protocol.
DO $security$
DECLARE v_table text;
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'agent_continuity_state','agent_continuity_tasks',
    'agent_continuity_events','agent_continuity_checkpoints'
  ] LOOP
    IF NOT (SELECT c.relrowsecurity FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
            WHERE n.nspname='private' AND c.relname=v_table) THEN
      RAISE EXCEPTION 'RLS is not enabled on private.%',v_table;
    END IF;
    IF has_table_privilege('anon',format('private.%I',v_table),'SELECT')
       OR has_table_privilege('anon',format('private.%I',v_table),'INSERT')
       OR has_table_privilege('authenticated',format('private.%I',v_table),'SELECT')
       OR has_table_privilege('authenticated',format('private.%I',v_table),'INSERT') THEN
      RAISE EXCEPTION 'Client role can access private.%',v_table;
    END IF;
    IF NOT has_table_privilege('service_role',format('private.%I',v_table),'SELECT')
       OR NOT has_table_privilege('service_role',format('private.%I',v_table),'INSERT')
       OR NOT has_table_privilege('service_role',format('private.%I',v_table),'UPDATE') THEN
      RAISE EXCEPTION 'service_role is missing privileges on private.%',v_table;
    END IF;
  END LOOP;
  IF has_schema_privilege('anon','private','USAGE')
     OR has_schema_privilege('authenticated','private','USAGE')
     OR NOT has_schema_privilege('service_role','private','USAGE') THEN
    RAISE EXCEPTION 'private schema USAGE grants are incorrect';
  END IF;
  IF has_function_privilege('anon','private.begin_agent_session(text)','EXECUTE')
     OR has_function_privilege('authenticated','private.begin_agent_session(text)','EXECUTE')
     OR NOT has_function_privilege('service_role','private.begin_agent_session(text)','EXECUTE') THEN
    RAISE EXCEPTION 'continuity RPC execute grants are incorrect';
  END IF;
END;
$security$;

SET ROLE service_role;
DO $flow$
DECLARE v_context jsonb; v_task jsonb; v_event uuid; v_checkpoint jsonb; v_count integer;
BEGIN
  v_context := private.begin_agent_session('continuity-test');
  IF v_context->>'found'<>'true' THEN RAISE EXCEPTION 'Session start did not return context'; END IF;
  IF jsonb_typeof(v_context->'open_tasks')<>'array'
     OR jsonb_typeof(v_context->'recent_events')<>'array' THEN
    RAISE EXCEPTION 'Context packet omitted task/event arrays';
  END IF;

  v_task := private.upsert_agent_continuity_task(jsonb_build_object(
    'project_key','continuity-test','task_id','SC-MEM-TEST-001',
    'title','Test continuity task','status','in_progress','priority',1,
    'objective','Prove task and checkpoint persistence.',
    'acceptance_gate','Task is returned by startup context.',
    'next_action','Save the first checkpoint.'
  ));
  IF v_task->'task'->>'status'<>'in_progress' THEN RAISE EXCEPTION 'Task status did not persist'; END IF;

  v_event := private.record_agent_continuity_event(
    'continuity-test','decision','Test decision persisted',
    jsonb_build_object('decision','store concise facts, not private thoughts'),
    'SC-MEM-TEST-001','high',
    jsonb_build_object('test','agent-continuity-memory'),ARRAY['test']
  );
  IF v_event IS NULL THEN RAISE EXCEPTION 'Event write returned no id'; END IF;

  v_checkpoint := private.save_agent_continuity_checkpoint(
    'continuity-test',jsonb_build_object(
      'active_task_id','SC-MEM-TEST-001','status','in_progress',
      'summary','Continuity system test checkpoint.',
      'next_action','Verify startup context and checkpoint freshness.',
      'completed_since_last','Created a task and wrote a durable decision event.',
      'blockers','[]'::jsonb,'open_loops','[]'::jsonb,
      'project_snapshot',jsonb_build_object('protocol_test',true),
      'source_refs',jsonb_build_object('ci','isolated-postgres')
    )
  );
  IF (v_checkpoint->>'checkpoint_no')::integer<>1 THEN RAISE EXCEPTION 'First checkpoint must be #1'; END IF;

  v_context := private.get_agent_continuity_context('continuity-test');
  IF v_context->'active_task'->>'task_id'<>'SC-MEM-TEST-001' THEN
    RAISE EXCEPTION 'Startup packet did not return active task';
  END IF;
  IF v_context->'latest_checkpoint'->>'next_action'<>'Verify startup context and checkpoint freshness.' THEN
    RAISE EXCEPTION 'Startup packet did not return latest checkpoint';
  END IF;
  IF (v_context->'health'->>'needs_checkpoint')::boolean THEN
    RAISE EXCEPTION 'Fresh checkpoint should clear needs_checkpoint';
  END IF;
  SELECT count(*) INTO v_count FROM private.agent_continuity_events WHERE project_key='continuity-test';
  IF v_count<>4 THEN RAISE EXCEPTION 'Expected 4 events after checkpoint, found %',v_count; END IF;

  PERFORM private.upsert_agent_continuity_task(jsonb_build_object(
    'project_key','continuity-test','task_id','SC-MEM-TEST-001',
    'title','Test continuity task','status','completed','priority',1,
    'objective','Prove task and checkpoint persistence.',
    'acceptance_gate','Completed task leaves the open queue.',
    'next_action','None.'
  ));
  v_context := private.get_agent_continuity_context('continuity-test');
  IF v_context->'active_task'<>'null'::jsonb THEN
    RAISE EXCEPTION 'Completed task should not remain active';
  END IF;
  IF (v_context->'health'->>'open_task_count')::integer<>0 THEN
    RAISE EXCEPTION 'Completed task should leave the open queue';
  END IF;
END;
$flow$;
RESET ROLE;
