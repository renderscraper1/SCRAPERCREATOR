-- Atomic task-dispatch regression suite. All fixtures are rolled back.
BEGIN;

INSERT INTO auth.users(id) VALUES
  ('71000000-0000-4000-8000-000000000001'),
  ('71000000-0000-4000-8000-000000000002'),
  ('71000000-0000-4000-8000-000000000003'),
  ('71000000-0000-4000-8000-000000000004');

SET LOCAL ROLE service_role;

INSERT INTO private.agent_principals(agent_key, display_name, role_key)
VALUES
  ('dispatch-qa-coordinator', 'Dispatch QA Coordinator', 'coordinator'),
  ('dispatch-qa-worker-a', 'Dispatch QA Worker A', 'worker'),
  ('dispatch-qa-worker-b', 'Dispatch QA Worker B', 'worker'),
  ('dispatch-qa-observer', 'Dispatch QA Observer', 'observer');

INSERT INTO private.agent_connections(
  principal_id, auth_user_id, transport_kind, claimed_account_label
)
SELECT p.principal_id, fixture.auth_user_id, 'human_operator', fixture.label
FROM (VALUES
  ('dispatch-qa-coordinator', '71000000-0000-4000-8000-000000000001'::uuid, 'Dispatch Coordinator QA'),
  ('dispatch-qa-worker-a', '71000000-0000-4000-8000-000000000002'::uuid, 'Dispatch Worker A QA'),
  ('dispatch-qa-worker-b', '71000000-0000-4000-8000-000000000003'::uuid, 'Dispatch Worker B QA'),
  ('dispatch-qa-observer', '71000000-0000-4000-8000-000000000004'::uuid, 'Dispatch Observer QA')
) AS fixture(agent_key, auth_user_id, label)
JOIN private.agent_principals AS p ON p.agent_key = fixture.agent_key;

INSERT INTO private.agent_continuity_state(project_key)
VALUES ('scrapercreator')
ON CONFLICT (project_key) DO NOTHING;

RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '71000000-0000-4000-8000-000000000001', true);
DO $snapshot_fixture$
DECLARE
 v_content text := '{"project_id":"SC-AI-ECOSYSTEM-001","marker":"DISPATCH_QA_SHARED_CONTEXT","checkpoint_no":177}';
 v_snapshot jsonb; v_published jsonb; v_snapshot_id uuid; v_hash text; v_spec_a jsonb; v_spec_b jsonb;
BEGIN
 v_snapshot := jsonb_build_object(
  'snapshot_version',1,'source_checkpoint_no',177,
  'sources',jsonb_build_array(
   jsonb_build_object('provider','supabase','project_ref','dqbutacrhqqdlvcaheuh','schema','private','relation','project_memory','record_key','scrapercreator'),
   jsonb_build_object('provider','supabase','project_ref','dqbutacrhqqdlvcaheuh','schema','private','relation','agent_continuity_events','record_key','1ddded9b-1fe4-4ea5-82cc-9b3db428491f','source_event_id','1ddded9b-1fe4-4ea5-82cc-9b3db428491f'),
   jsonb_build_object('provider','supabase','project_ref','dqbutacrhqqdlvcaheuh','schema','private','relation','agent_continuity_checkpoints','record_key','177')
  ),
  'content_utf8',v_content
 );
 v_published := public.agent_publish_shared_context_snapshot(v_snapshot,'72000000-0000-4000-8000-000000000020');
 v_snapshot_id := (v_published->>'snapshot_event_id')::uuid;
 v_hash := v_published->>'content_sha256';
 PERFORM set_config('test.dispatch.snapshot_id',v_snapshot_id::text,true);
 PERFORM set_config('test.dispatch.snapshot_sha256',v_hash,true);
 v_spec_a := public.agent_append_event(
  'decision','Execution spec for dispatch QA parent',
  jsonb_build_object(
   'record_kind','execution_spec','spec_id','DISPATCH-QA-PARENT','version',1,
   'title','Dispatch QA parent','objective','Parent task',
   'acceptance_gate',jsonb_build_array('Parent is completed'),
   'operator_agent_key','dispatch-qa-worker-a',
   'operator_instructions',jsonb_build_array('Work on parent using the shared snapshot.'),
   'full_task_prompt','Dispatch QA parent prompt with shared context.',
   'shared_context_snapshot_event_id',v_snapshot_id,'shared_context_snapshot_sha256',v_hash,
   'coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177
  ),
  NULL,NULL,
  jsonb_build_object('shared_context_snapshot_event_id',v_snapshot_id,'shared_context_snapshot_sha256',v_hash,'coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177),
  ARRAY['execution_spec','dispatch-qa'],'72000000-0000-4000-8000-000000000021'
 );
 v_spec_b := public.agent_append_event(
  'decision','Execution spec for dispatch QA child',
  jsonb_build_object(
   'record_kind','execution_spec','spec_id','DISPATCH-QA-CHILD','version',1,
   'title','Dispatch QA child','objective','Child task',
   'acceptance_gate',jsonb_build_array('Parent must be completed first'),
   'operator_agent_key','dispatch-qa-worker-b',
   'operator_instructions',jsonb_build_array('Wait for the parent, then use the shared snapshot.'),
   'full_task_prompt','Dispatch QA child prompt with shared context.',
   'shared_context_snapshot_event_id',v_snapshot_id,'shared_context_snapshot_sha256',v_hash,
   'coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177
  ),
  NULL,NULL,
  jsonb_build_object('shared_context_snapshot_event_id',v_snapshot_id,'shared_context_snapshot_sha256',v_hash,'coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177),
  ARRAY['execution_spec','dispatch-qa'],'72000000-0000-4000-8000-000000000022'
 );
 PERFORM set_config('test.dispatch.spec_a',v_spec_a->>'event_id',true);
 PERFORM set_config('test.dispatch.spec_b',v_spec_b->>'event_id',true);
END;
$snapshot_fixture$;

RESET ROLE;

DO $policy$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_policies
    WHERE schemaname = 'private'
      AND tablename = 'agent_continuity_tasks'
      AND policyname = 'agent_gateway_owner_dispatch_insert'
      AND cmd = 'INSERT'
      AND 'agent_gateway_owner' = ANY(roles)
      AND with_check ILIKE '%project_key = ''scrapercreator''%'
      AND with_check ILIKE '%status = ''queued''%'
      AND with_check ILIKE '%assigned_agent_key IS NOT NULL%'
      AND with_check ILIKE '%source_refs ? ''dispatched_by''%'
      AND with_check ILIKE '%source_refs ? ''dispatch_request_id''%'
  ) THEN
    RAISE EXCEPTION 'dispatch RLS policy must be scoped to assigned, queued, provenance-marked tasks';
  END IF;
END;
$policy$;

DO $acl$
BEGIN
  IF has_function_privilege('anon', 'public.agent_list_dispatch_targets()', 'EXECUTE')
     OR has_function_privilege('anon', 'public.agent_dispatch_tasks(jsonb, uuid)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.agent_list_dispatch_targets()', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.agent_dispatch_tasks(jsonb, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'anonymous role must not execute task-dispatch RPCs';
  END IF;
  IF has_function_privilege('authenticated', 'public.agent_list_dispatch_targets()', 'EXECUTE') IS NOT TRUE
     OR has_function_privilege('authenticated', 'public.agent_dispatch_tasks(jsonb, uuid)', 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'authenticated role must execute task-dispatch RPCs';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM private.agent_role_capabilities
    WHERE role_key = 'coordinator' AND capability = 'task.dispatch'
  ) OR EXISTS (
    SELECT 1 FROM private.agent_role_capabilities
    WHERE role_key <> 'coordinator' AND capability = 'task.dispatch'
  ) THEN
    RAISE EXCEPTION 'task.dispatch must be provisioned only to the coordinator role';
  END IF;
END;
$acl$;

SET LOCAL ROLE anon;
DO $anon$
BEGIN
  BEGIN
    PERFORM public.agent_list_dispatch_targets();
    RAISE EXCEPTION 'anon executed dispatch target listing';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END;
$anon$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '71000000-0000-4000-8000-000000000001', true);

DO $coordinator$
DECLARE
  targets jsonb;
  dispatched jsonb;
  replay jsonb;
  parent_and_child jsonb;
  invalid_batch jsonb;
BEGIN
  targets := public.agent_list_dispatch_targets();
  -- Existing Bridge operators may also have task.claim; this test asserts the fixture
  -- principals are present and the fixture observer is absent, without requiring an empty project.
  IF (targets->>'count')::integer < 3
     OR NOT (targets->'targets' @> '[{"agent_key":"dispatch-qa-coordinator"}]'::jsonb)
     OR NOT (targets->'targets' @> '[{"agent_key":"dispatch-qa-worker-a"}]'::jsonb)
     OR NOT (targets->'targets' @> '[{"agent_key":"dispatch-qa-worker-b"}]'::jsonb)
     OR (targets->'targets' @> '[{"agent_key":"dispatch-qa-observer"}]'::jsonb) THEN
    RAISE EXCEPTION 'dispatch target listing did not return only active task.claim principals: %', targets;
  END IF;

  parent_and_child := jsonb_build_array(
    jsonb_build_object(
      'task_id', 'DISPATCH-QA-PARENT',
      'title', 'Dispatch QA parent',
      'priority', 1,
      'objective', 'Parent task',
      'acceptance_gate', 'Parent is completed',
      'next_action', 'Work on parent',
      'assigned_agent_key', 'dispatch-qa-worker-a',
      'dependencies', '[]'::jsonb,
      'source_refs', jsonb_build_object(
        'execution_spec_event_id',current_setting('test.dispatch.spec_a'),
        'shared_context_snapshot_event_id',current_setting('test.dispatch.snapshot_id'),
        'shared_context_snapshot_sha256',current_setting('test.dispatch.snapshot_sha256'),
        'coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177
      )
    ),
    jsonb_build_object(
      'task_id', 'DISPATCH-QA-CHILD',
      'title', 'Dispatch QA child',
      'priority', 2,
      'objective', 'Child task',
      'acceptance_gate', 'Parent must be completed first',
      'next_action', 'Wait for parent',
      'assigned_agent_key', 'dispatch-qa-worker-b',
      'dependencies', '["DISPATCH-QA-PARENT"]'::jsonb,
      'source_refs', jsonb_build_object(
        'execution_spec_event_id',current_setting('test.dispatch.spec_b'),
        'shared_context_snapshot_event_id',current_setting('test.dispatch.snapshot_id'),
        'shared_context_snapshot_sha256',current_setting('test.dispatch.snapshot_sha256'),
        'coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177
      )
    )
  );

  dispatched := public.agent_dispatch_tasks(
    parent_and_child,
    '72000000-0000-4000-8000-000000000001'
  );

  IF dispatched->>'dispatched' IS DISTINCT FROM 'true'
     OR dispatched->>'task_count' IS DISTINCT FROM '2'
     OR jsonb_array_length(dispatched->'tasks') <> 2 THEN
    RAISE EXCEPTION 'two-task batch did not dispatch atomically: %', dispatched;
  END IF;

  IF NOT (dispatched->'tasks' @> '[{"task_id":"DISPATCH-QA-PARENT","status":"queued","assigned_agent_key":"dispatch-qa-worker-a"}]'::jsonb)
     OR NOT (dispatched->'tasks' @> '[{"task_id":"DISPATCH-QA-CHILD","status":"queued","assigned_agent_key":"dispatch-qa-worker-b","dependencies":["DISPATCH-QA-PARENT"]}]'::jsonb) THEN
    RAISE EXCEPTION 'dispatched task response does not preserve assignment/dependencies: %', dispatched;
  END IF;

  replay := public.agent_dispatch_tasks(
    parent_and_child,
    '72000000-0000-4000-8000-000000000001'
  );
  IF replay IS DISTINCT FROM dispatched THEN
    RAISE EXCEPTION 'same request ID and payload did not replay the original response';
  END IF;

  BEGIN
    PERFORM public.agent_dispatch_tasks(
      jsonb_set(parent_and_child, '{0,title}', '"Different title"'::jsonb),
      '72000000-0000-4000-8000-000000000001'
    );
    RAISE EXCEPTION 'idempotency request ID accepted a different payload';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  -- A bad second item must not leave the valid first item behind.
  invalid_batch := jsonb_build_array(
    jsonb_build_object(
      'task_id', 'DISPATCH-QA-ATOMIC-ROLLBACK',
      'title', 'Must not persist',
      'priority', 1,
      'assigned_agent_key', 'dispatch-qa-worker-a'
    ),
    jsonb_build_object(
      'task_id', 'DISPATCH-QA-INVALID-ASSIGNEE',
      'title', 'Invalid assignee',
      'priority', 1,
      'assigned_agent_key', 'not-an-active-agent'
    )
  );
  BEGIN
    PERFORM public.agent_dispatch_tasks(
      invalid_batch,
      '72000000-0000-4000-8000-000000000002'
    );
    RAISE EXCEPTION 'invalid assignee batch was dispatched';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
  BEGIN
    PERFORM public.agent_dispatch_tasks(
      jsonb_build_array(
        jsonb_build_object('task_id','DUPLICATE-ID','title','One','priority',1,'assigned_agent_key','dispatch-qa-worker-a'),
        jsonb_build_object('task_id','DUPLICATE-ID','title','Two','priority',2,'assigned_agent_key','dispatch-qa-worker-b')
      ),
      '72000000-0000-4000-8000-000000000003'
    );
    RAISE EXCEPTION 'duplicate task IDs were accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_dispatch_tasks(
      jsonb_build_array(
        jsonb_build_object('task_id','MISSING-DEP','title','Missing dependency','priority',1,
          'assigned_agent_key','dispatch-qa-worker-a','dependencies','["DOES-NOT-EXIST"]'::jsonb)
      ),
      '72000000-0000-4000-8000-000000000004'
    );
    RAISE EXCEPTION 'unknown dependency was accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_dispatch_tasks(
      jsonb_build_array(
        jsonb_build_object('task_id','CYCLE-A','title','Cycle A','priority',1,
          'assigned_agent_key','dispatch-qa-worker-a','dependencies','["CYCLE-B"]'::jsonb),
        jsonb_build_object('task_id','CYCLE-B','title','Cycle B','priority',1,
          'assigned_agent_key','dispatch-qa-worker-b','dependencies','["CYCLE-A"]'::jsonb)
      ),
      '72000000-0000-4000-8000-000000000005'
    );
    RAISE EXCEPTION 'cyclic dependencies were accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_dispatch_tasks(
      jsonb_build_array(
        jsonb_build_object('task_id','BAD-PRIORITY','title','Bad priority','priority',9,
          'assigned_agent_key','dispatch-qa-worker-a')
      ),
      '72000000-0000-4000-8000-000000000006'
    );
    RAISE EXCEPTION 'out-of-range priority was accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

END;
$coordinator$;

SELECT set_config('request.jwt.claim.sub', '71000000-0000-4000-8000-000000000002', true);
DO $worker_a$
DECLARE
  claimable jsonb;
BEGIN
  claimable := public.agent_list_claimable_tasks(50);
  IF NOT (claimable @> '[{"task_id":"DISPATCH-QA-PARENT"}]'::jsonb) THEN
    RAISE EXCEPTION 'assigned worker could not see its dispatched parent task';
  END IF;
  IF claimable @> '[{"task_id":"DISPATCH-QA-CHILD"}]'::jsonb THEN
    RAISE EXCEPTION 'child task became claimable before its dependency completed';
  END IF;

  BEGIN
    PERFORM public.agent_list_dispatch_targets();
    RAISE EXCEPTION 'worker read coordinator dispatch targets';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
  BEGIN
    PERFORM public.agent_dispatch_tasks(
      '[{"task_id":"WORKER-DISPATCH","title":"No","priority":1,"assigned_agent_key":"dispatch-qa-worker-a"}]'::jsonb,
      '72000000-0000-4000-8000-000000000007'
    );
    RAISE EXCEPTION 'worker dispatched a task';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
END;
$worker_a$;

-- The actual assignee of the child must not see it as claimable until its parent completes.
SELECT set_config('request.jwt.claim.sub', '71000000-0000-4000-8000-000000000003', true);
DO $worker_b_dependency_gate$
DECLARE
  claimable jsonb;
BEGIN
  claimable := public.agent_list_claimable_tasks(50);
  IF claimable @> '[{"task_id":"DISPATCH-QA-CHILD"}]'::jsonb THEN
    RAISE EXCEPTION 'assigned child was claimable before its dependency completed';
  END IF;
END;
$worker_b_dependency_gate$;

RESET ROLE;
SET LOCAL ROLE service_role;
UPDATE private.agent_continuity_tasks
SET status = 'completed',
    completed_at = clock_timestamp(),
    updated_at = clock_timestamp()
WHERE project_key = 'scrapercreator'
  AND task_id = 'DISPATCH-QA-PARENT';
RESET ROLE;
SET LOCAL ROLE authenticated;
DO $worker_b_dependency_release$
DECLARE
  claimable jsonb;
BEGIN
  claimable := public.agent_list_claimable_tasks(50);
  IF NOT (claimable @> '[{"task_id":"DISPATCH-QA-CHILD"}]'::jsonb) THEN
    RAISE EXCEPTION 'assigned child did not become claimable after its dependency completed';
  END IF;
END;
$worker_b_dependency_release$;

-- Even if a future ACL mistake grants task.dispatch to a worker role, the RPC
-- has an independent role_key guard and must remain coordinator-only.
RESET ROLE;
SET LOCAL ROLE service_role;
INSERT INTO private.agent_role_capabilities(role_key, capability)
VALUES ('worker', 'task.dispatch')
ON CONFLICT (role_key, capability) DO NOTHING;
RESET ROLE;

SET LOCAL ROLE authenticated;
DO $role_guard$
BEGIN
  BEGIN
    PERFORM public.agent_list_dispatch_targets();
    RAISE EXCEPTION 'worker with an accidentally granted capability passed the coordinator role guard';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
  BEGIN
    PERFORM public.agent_dispatch_tasks(
      '[{"task_id":"WORKER-ROLE-GUARD","title":"No","priority":1,"assigned_agent_key":"dispatch-qa-worker-a"}]'::jsonb,
      '72000000-0000-4000-8000-000000000008'
    );
    RAISE EXCEPTION 'worker with an accidentally granted capability dispatched a task';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
END;
$role_guard$;

SELECT set_config('request.jwt.claim.sub', '71000000-0000-4000-8000-000000000004', true);
DO $observer$
BEGIN
  BEGIN
    PERFORM public.agent_list_dispatch_targets();
    RAISE EXCEPTION 'observer listed dispatch targets';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
  BEGIN
    PERFORM public.agent_dispatch_tasks(
      '[{"task_id":"OBSERVER-DISPATCH","title":"No","priority":1,"assigned_agent_key":"dispatch-qa-worker-a"}]'::jsonb,
      '72000000-0000-4000-8000-000000000009'
    );
    RAISE EXCEPTION 'observer dispatched a task';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
END;
$observer$;

RESET ROLE;

DO $persistence$
BEGIN
  IF EXISTS (
    SELECT 1 FROM private.agent_continuity_tasks
    WHERE project_key = 'scrapercreator'
      AND task_id = 'DISPATCH-QA-ATOMIC-ROLLBACK'
  ) THEN
    RAISE EXCEPTION 'invalid batch left a partially inserted task';
  END IF;
  IF (SELECT count(*) FROM private.agent_continuity_tasks
      WHERE project_key='scrapercreator'
        AND task_id IN ('DISPATCH-QA-PARENT','DISPATCH-QA-CHILD')) <> 2 THEN
    RAISE EXCEPTION 'expected dispatch task count does not match persisted rows';
  END IF;
  IF (SELECT count(*) FROM private.agent_activity_log
      WHERE action='agent_dispatch_tasks'
        AND connection_id = (
          SELECT connection_id FROM private.agent_connections
          WHERE auth_user_id = '71000000-0000-4000-8000-000000000001'
        )
        AND request_id = '72000000-0000-4000-8000-000000000001'
        AND task_id IS NULL
        AND details->>'task_count' = '2'
        AND details->'tasks' @> '[{"task_id":"DISPATCH-QA-PARENT"},{"task_id":"DISPATCH-QA-CHILD"}]'::jsonb
  ) <> 1 THEN
    RAISE EXCEPTION 'one attributed batch activity with both task IDs was not recorded';
  END IF;
  IF (SELECT count(*) FROM private.agent_continuity_events
      WHERE event_type='task_created'
        AND task_id IN ('DISPATCH-QA-PARENT','DISPATCH-QA-CHILD')) <> 2 THEN
    RAISE EXCEPTION 'task_created events were not recorded';
  END IF;
END;
$persistence$;

ROLLBACK;
SELECT 'PASS: coordinator-only atomic task dispatch, active target discovery, role guard, dependency DAG, assignment, idempotency, rollback, audit rows and worker claim visibility' AS result;
