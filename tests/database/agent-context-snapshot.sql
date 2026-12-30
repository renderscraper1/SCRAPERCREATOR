-- P2 Bridge context snapshot regression. Every fixture and task write is rolled back.
BEGIN;

INSERT INTO auth.users(id) VALUES
  ('73000000-0000-4000-8000-000000000001'),
  ('73000000-0000-4000-8000-000000000002'),
  ('73000000-0000-4000-8000-000000000003');

SET LOCAL ROLE service_role;
INSERT INTO private.agent_principals(agent_key, display_name, role_key)
VALUES
  ('snapshot-qa-coordinator', 'Snapshot QA Coordinator', 'coordinator'),
  ('snapshot-qa-worker-a', 'Snapshot QA Worker A', 'worker'),
  ('snapshot-qa-worker-b', 'Snapshot QA Worker B', 'worker'),
  ('snapshot-qa-observer', 'Snapshot QA Observer', 'observer');

INSERT INTO private.agent_connections(principal_id, auth_user_id, transport_kind, claimed_account_label)
SELECT p.principal_id, v.auth_user_id, 'human_operator', v.label
FROM (VALUES
  ('snapshot-qa-coordinator', '73000000-0000-4000-8000-000000000001'::uuid, 'Snapshot Coordinator QA'),
  ('snapshot-qa-worker-a', '73000000-0000-4000-8000-000000000002'::uuid, 'Snapshot Worker A QA'),
  ('snapshot-qa-worker-b', '73000000-0000-4000-8000-000000000003'::uuid, 'Snapshot Worker B QA')
) AS v(agent_key, auth_user_id, label)
JOIN private.agent_principals p ON p.agent_key=v.agent_key;

INSERT INTO private.agent_continuity_state(project_key)
VALUES ('scrapercreator')
ON CONFLICT (project_key) DO NOTHING;
RESET ROLE;

DO $acl$
BEGIN
  IF NOT has_function_privilege('authenticated',
       'public.agent_publish_shared_context_snapshot(jsonb,uuid)', 'EXECUTE')
     OR has_function_privilege('anon',
       'public.agent_publish_shared_context_snapshot(jsonb,uuid)', 'EXECUTE')
     OR has_function_privilege('service_role',
       'public.agent_publish_shared_context_snapshot(jsonb,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'snapshot publication must be callable only through authenticated RPC';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM private.agent_role_capabilities
    WHERE role_key='coordinator' AND capability='memory.snapshot.publish'
  ) OR EXISTS (
    SELECT 1 FROM private.agent_role_capabilities
    WHERE role_key <> 'coordinator' AND capability='memory.snapshot.publish'
  ) THEN
    RAISE EXCEPTION 'memory.snapshot.publish must belong only to the coordinator role';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgname='agent_context_snapshot_immutable' AND NOT tgisinternal
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgname='agent_task_snapshot_binding' AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'snapshot immutability and task-binding triggers must be installed';
  END IF;
END;
$acl$;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '73000000-0000-4000-8000-000000000001', true);

DO $publish$
DECLARE
  v_content text := '{"project_id":"SC-AI-ECOSYSTEM-001","purpose":"snapshot-qa","checkpoint_no":177}';
  v_snapshot jsonb;
  v_first jsonb;
  v_replay jsonb;
  v_snapshot_id uuid;
  v_hash text;
  v_read jsonb;
  v_spec_a uuid;
  v_spec_b uuid;
  v_dispatch jsonb;
  v_bad_tasks jsonb;
BEGIN
  v_snapshot := jsonb_build_object(
    'snapshot_version', 1,
    'source_checkpoint_no', 177,
    'sources', jsonb_build_array(
      jsonb_build_object(
        'provider','supabase','project_ref','dqbutacrhqqdlvcaheuh',
        'schema','private','relation','project_memory','record_key','scrapercreator'
      ),
      jsonb_build_object(
        'provider','supabase','project_ref','dqbutacrhqqdlvcaheuh',
        'schema','private','relation','agent_continuity_events',
        'record_key','1ddded9b-1fe4-4ea5-82cc-9b3db428491f',
        'source_event_id','1ddded9b-1fe4-4ea5-82cc-9b3db428491f'
      ),
      jsonb_build_object(
        'provider','supabase','project_ref','dqbutacrhqqdlvcaheuh',
        'schema','private','relation','agent_continuity_checkpoints','record_key','177'
      )
    ),
    'content_utf8', v_content
  );

  v_first := public.agent_publish_shared_context_snapshot(
    v_snapshot, '73000000-0000-4000-8000-000000000001'
  );
  v_replay := public.agent_publish_shared_context_snapshot(
    v_snapshot, '73000000-0000-4000-8000-000000000001'
  );
  IF v_first IS DISTINCT FROM v_replay
     OR v_first->>'published' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'identical request replay did not return the original snapshot response';
  END IF;
  v_snapshot_id := (v_first->>'snapshot_event_id')::uuid;
  v_hash := v_first->>'content_sha256';
  PERFORM set_config('test.p2_snapshot_event_id', v_snapshot_id::text, true);
  PERFORM set_config('test.p2_snapshot_event_sha256', v_hash, true);

  IF v_hash IS DISTINCT FROM '9a07a0404bb33552817a5a34c9ea155ece0273fc70ca1011a4ef45a90bb4f544' THEN
    RAISE EXCEPTION 'publisher did not store a server-computed exact UTF-8 SHA-256';
  END IF;

  v_read := public.agent_read_event(v_snapshot_id);
  IF v_read->'details'->>'record_kind' IS DISTINCT FROM 'shared_context_snapshot'
     OR v_read->'details'->>'content_utf8' IS DISTINCT FROM v_content
     OR v_read->'details'->>'content_sha256' IS DISTINCT FROM v_hash
     OR v_read->'details'->>'provenance_kind' IS DISTINCT FROM 'operator_attested' THEN
    RAISE EXCEPTION 'snapshot event readback differs from the exact published content/provenance';
  END IF;

  BEGIN
    PERFORM public.agent_publish_shared_context_snapshot(
      jsonb_set(v_snapshot, '{content_utf8}', to_jsonb(v_content || ' changed')),
      '73000000-0000-4000-8000-000000000001'
    );
    RAISE EXCEPTION 'same request ID accepted a different snapshot payload';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  -- The generic event RPC must not bypass the idempotent snapshot publisher.
  BEGIN
    PERFORM public.agent_append_event(
      'decision',
      'Attempted snapshot insert through generic event RPC',
      jsonb_build_object('record_kind','shared_context_snapshot'),
      NULL,
      NULL,
      '{}'::jsonb,
      ARRAY['shared_context_snapshot'],
      '73000000-0000-4000-8000-000000000010'
    );
    RAISE EXCEPTION 'generic event RPC bypassed the dedicated snapshot publisher';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  v_spec_a := (public.agent_append_event(
    'decision',
    'Snapshot QA task spec A',
    jsonb_build_object(
      'record_kind','execution_spec',
      'spec_id','SNAPSHOT-QA-TASK-A',
      'version',1,
      'title','Snapshot QA task A',
      'objective','Read and verify a shared context snapshot',
      'acceptance_gate',jsonb_build_array('Prompt contains verified snapshot content'),
      'operator_agent_key','snapshot-qa-worker-a',
      'operator_instructions',jsonb_build_array('Include the verified snapshot marker in the report.'),
      'full_task_prompt','Execute SNAPSHOT-QA-TASK-A and cite the shared context marker.',
      'shared_context_snapshot_event_id',v_snapshot_id,
      'shared_context_snapshot_sha256',v_hash,
      'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
      'source_checkpoint_no',177
    ),
    NULL, NULL,
    jsonb_build_object(
      'shared_context_snapshot_event_id',v_snapshot_id,
      'shared_context_snapshot_sha256',v_hash,
      'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
      'source_checkpoint_no',177
    ),
    ARRAY['execution_spec','snapshot-qa'],
    '73000000-0000-4000-8000-000000000002'
  )->>'event_id')::uuid;

  v_spec_b := (public.agent_append_event(
    'decision',
    'Snapshot QA task spec B',
    jsonb_build_object(
      'record_kind','execution_spec',
      'spec_id','SNAPSHOT-QA-TASK-B',
      'version',1,
      'title','Snapshot QA task B',
      'objective','Read the identical shared context snapshot',
      'acceptance_gate',jsonb_build_array('Prompt contains verified snapshot content'),
      'operator_agent_key','snapshot-qa-worker-b',
      'operator_instructions',jsonb_build_array('Confirm the same digest as worker A.'),
      'full_task_prompt','Execute SNAPSHOT-QA-TASK-B and cite the shared context marker.',
      'shared_context_snapshot_event_id',v_snapshot_id,
      'shared_context_snapshot_sha256',v_hash,
      'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
      'source_checkpoint_no',177
    ),
    NULL, NULL,
    jsonb_build_object(
      'shared_context_snapshot_event_id',v_snapshot_id,
      'shared_context_snapshot_sha256',v_hash,
      'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
      'source_checkpoint_no',177
    ),
    ARRAY['execution_spec','snapshot-qa'],
    '73000000-0000-4000-8000-000000000003'
  )->>'event_id')::uuid;

  v_dispatch := public.agent_dispatch_tasks(
    jsonb_build_array(
      jsonb_build_object(
        'task_id','SNAPSHOT-QA-TASK-A','title','Snapshot QA task A','priority',1,
        'objective','Read and verify a shared context snapshot',
        'acceptance_gate','Prompt contains verified snapshot content',
        'next_action','Copy the prompt and inspect the snapshot marker',
        'assigned_agent_key','snapshot-qa-worker-a','dependencies','[]'::jsonb,
        'source_refs',jsonb_build_object(
          'execution_spec_event_id',v_spec_a,
          'shared_context_snapshot_event_id',v_snapshot_id,
          'shared_context_snapshot_sha256',v_hash,
          'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
          'source_checkpoint_no',177
        )
      ),
      jsonb_build_object(
        'task_id','SNAPSHOT-QA-TASK-B','title','Snapshot QA task B','priority',1,
        'objective','Read the identical shared context snapshot',
        'acceptance_gate','Prompt contains verified snapshot content',
        'next_action','Compare snapshot digest with worker A',
        'assigned_agent_key','snapshot-qa-worker-b','dependencies','[]'::jsonb,
        'source_refs',jsonb_build_object(
          'execution_spec_event_id',v_spec_b,
          'shared_context_snapshot_event_id',v_snapshot_id,
          'shared_context_snapshot_sha256',v_hash,
          'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
          'source_checkpoint_no',177
        )
      )
    ),
    '73000000-0000-4000-8000-000000000004'
  );

  IF v_dispatch->>'task_count' IS DISTINCT FROM '2'
     OR public.agent_read_task('SNAPSHOT-QA-TASK-A')->'source_refs'->>'shared_context_snapshot_event_id' IS DISTINCT FROM v_snapshot_id::text
     OR public.agent_read_task('SNAPSHOT-QA-TASK-A')->'source_refs'->>'shared_context_snapshot_sha256' IS DISTINCT FROM v_hash
     OR public.agent_read_task('SNAPSHOT-QA-TASK-B')->'source_refs'->>'shared_context_snapshot_event_id' IS DISTINCT FROM v_snapshot_id::text
     OR public.agent_read_task('SNAPSHOT-QA-TASK-B')->'source_refs'->>'shared_context_snapshot_sha256' IS DISTINCT FROM v_hash THEN
    RAISE EXCEPTION 'valid task batch was not bound to the exact shared snapshot';
  END IF;

  -- Wrong/missing digests, provenance and execution-spec bindings are rejected by the INSERT trigger.
  v_bad_tasks := jsonb_build_array(jsonb_build_object(
    'task_id','SNAPSHOT-QA-BAD-HASH','title','Bad hash','priority',1,
    'assigned_agent_key','snapshot-qa-worker-a','dependencies','[]'::jsonb,
    'source_refs',jsonb_build_object(
      'execution_spec_event_id',v_spec_a,
      'shared_context_snapshot_event_id',v_snapshot_id,
      'shared_context_snapshot_sha256',repeat('0',64),
      'coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177
    )
  ));
  BEGIN
    PERFORM public.agent_dispatch_tasks(v_bad_tasks,'73000000-0000-4000-8000-000000000005');
    RAISE EXCEPTION 'dispatch accepted a snapshot digest mismatch';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  v_bad_tasks := jsonb_build_array(jsonb_build_object(
    'task_id','SNAPSHOT-QA-MISSING','title','Missing snapshot','priority',1,
    'assigned_agent_key','snapshot-qa-worker-a','dependencies','[]'::jsonb,
    'source_refs',jsonb_build_object('execution_spec_event_id',v_spec_a)
  ));
  BEGIN
    PERFORM public.agent_dispatch_tasks(v_bad_tasks,'73000000-0000-4000-8000-000000000006');
    RAISE EXCEPTION 'dispatch accepted a missing snapshot pointer';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  v_bad_tasks := jsonb_build_array(jsonb_build_object(
    'task_id','SNAPSHOT-QA-WRONG-SOURCE','title','Wrong source','priority',1,
    'assigned_agent_key','snapshot-qa-worker-a','dependencies','[]'::jsonb,
    'source_refs',jsonb_build_object(
      'execution_spec_event_id',v_spec_a,
      'shared_context_snapshot_event_id',v_snapshot_id,
      'shared_context_snapshot_sha256',v_hash,
      'coordinator_project_ref','not-the-coordinator','source_checkpoint_no',177
    )
  ));
  BEGIN
    PERFORM public.agent_dispatch_tasks(v_bad_tasks,'73000000-0000-4000-8000-000000000007');
    RAISE EXCEPTION 'dispatch accepted a wrong Coordinator project reference';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  v_bad_tasks := jsonb_build_array(jsonb_build_object(
    'task_id','SNAPSHOT-QA-WRONG-SPEC','title','Wrong spec','priority',1,
    'assigned_agent_key','snapshot-qa-worker-b','dependencies','[]'::jsonb,
    'source_refs',jsonb_build_object(
      'execution_spec_event_id',v_spec_a,
      'shared_context_snapshot_event_id',v_snapshot_id,
      'shared_context_snapshot_sha256',v_hash,
      'coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177
    )
  ));
  BEGIN
    PERFORM public.agent_dispatch_tasks(v_bad_tasks,'73000000-0000-4000-8000-000000000008');
    RAISE EXCEPTION 'dispatch accepted a spec assigned to a different operator/task';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;
END;
$publish$;

SELECT set_config('request.jwt.claim.sub', '73000000-0000-4000-8000-000000000002', true);
DO $worker_a$
DECLARE
  v_snapshot_id uuid := current_setting('test.p2_snapshot_event_id')::uuid;
  v_snapshot jsonb;
  v_read jsonb;
BEGIN
  v_read := public.agent_read_event(v_snapshot_id);
  IF v_read->'details'->>'content_utf8' IS DISTINCT FROM
     '{"project_id":"SC-AI-ECOSYSTEM-001","purpose":"snapshot-qa","checkpoint_no":177}' THEN
    RAISE EXCEPTION 'worker A did not read the exact immutable snapshot content';
  END IF;
  v_snapshot := jsonb_build_object(
    'snapshot_version',1,'source_checkpoint_no',177,
    'sources','[]'::jsonb,
    'content_utf8','{"project_id":"SC-AI-ECOSYSTEM-001"}'
  );
  BEGIN
    PERFORM public.agent_publish_shared_context_snapshot(v_snapshot,'73000000-0000-4000-8000-000000000009');
    RAISE EXCEPTION 'worker published a shared context snapshot';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
END;
$worker_a$;

SELECT set_config('request.jwt.claim.sub', '73000000-0000-4000-8000-000000000003', true);
DO $worker_b$
DECLARE
  v_snapshot_id uuid := current_setting('test.p2_snapshot_event_id')::uuid;
  v_read jsonb;
BEGIN
  v_read := public.agent_read_event(v_snapshot_id);
  IF v_read->'details'->>'content_sha256' IS DISTINCT FROM
     '9a07a0404bb33552817a5a34c9ea155ece0273fc70ca1011a4ef45a90bb4f544' THEN
    RAISE EXCEPTION 'worker B did not read the same verified digest as worker A';
  END IF;
END;
$worker_b$;

RESET ROLE;

-- Revocation denies new publication but preserves read access to an already published snapshot.
SET LOCAL ROLE service_role;
DELETE FROM private.agent_role_capabilities
WHERE role_key='coordinator' AND capability='memory.snapshot.publish';
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','73000000-0000-4000-8000-000000000001',true);
DO $revocation$
DECLARE
  v_snapshot_id uuid := current_setting('test.p2_snapshot_event_id')::uuid;
  v_hash text := current_setting('test.p2_snapshot_event_sha256');
  v_read jsonb;
  v_denied boolean := false;
  v_snapshot jsonb := jsonb_build_object(
    'snapshot_version',1,
    'source_checkpoint_no',177,
    'sources',jsonb_build_array(
      jsonb_build_object('provider','supabase','project_ref','dqbutacrhqqdlvcaheuh','schema','private','relation','project_memory','record_key','scrapercreator'),
      jsonb_build_object('provider','supabase','project_ref','dqbutacrhqqdlvcaheuh','schema','private','relation','agent_continuity_events','record_key','1ddded9b-1fe4-4ea5-82cc-9b3db428491f','source_event_id','1ddded9b-1fe4-4ea5-82cc-9b3db428491f'),
      jsonb_build_object('provider','supabase','project_ref','dqbutacrhqqdlvcaheuh','schema','private','relation','agent_continuity_checkpoints','record_key','177')
    ),
    'content_utf8','{"project_id":"SC-AI-ECOSYSTEM-001","marker":"NEW_PUBLICATION_MUST_BE_DENIED_AFTER_REVOCATION"}'
  );
BEGIN
  v_read := public.agent_read_event(v_snapshot_id);
  IF v_read->'details'->>'content_sha256' IS DISTINCT FROM v_hash
     OR v_read->'details'->>'content_utf8' IS DISTINCT FROM
       '{"project_id":"SC-AI-ECOSYSTEM-001","purpose":"snapshot-qa","checkpoint_no":177}' THEN
    RAISE EXCEPTION 'existing snapshot became unreadable or changed after publication capability revocation';
  END IF;

  BEGIN
    PERFORM public.agent_publish_shared_context_snapshot(
      v_snapshot,'73000000-0000-4000-8000-000000000011'
    );
  EXCEPTION WHEN SQLSTATE '42501' THEN
    v_denied := true;
  END;
  IF NOT v_denied THEN
    RAISE EXCEPTION 'new snapshot publication succeeded after memory.snapshot.publish was revoked';
  END IF;
END;
$revocation$;
RESET ROLE;

-- Restore the shared role capability inside this test transaction so the next dispatch suite
-- can run in the same combined BEGIN/ROLLBACK verification invocation.
SET LOCAL ROLE service_role;
INSERT INTO private.agent_role_capabilities(role_key,capability)
VALUES ('coordinator','memory.snapshot.publish')
ON CONFLICT (role_key,capability) DO NOTHING;
RESET ROLE;

DO $immutability$
DECLARE
  v_snapshot_id uuid := (
    SELECT event_id FROM private.agent_continuity_events
    WHERE details->>'record_kind'='shared_context_snapshot'
      AND summary='Immutable shared context snapshot from canonical Coordinator memory'
    ORDER BY created_at DESC LIMIT 1
  );
BEGIN
  BEGIN
    UPDATE private.agent_continuity_events
    SET details = details || jsonb_build_object('content_utf8','tampered')
    WHERE event_id=v_snapshot_id;
    RAISE EXCEPTION 'snapshot event was mutable';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
  BEGIN
    DELETE FROM private.agent_continuity_events WHERE event_id=v_snapshot_id;
    RAISE EXCEPTION 'snapshot event was deletable';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
END;
$immutability$;

ROLLBACK;
SELECT 'PASS: coordinator-only snapshot publication, server SHA-256, idempotency, worker read parity, immutable events and dispatch/spec pointer enforcement' AS result;
