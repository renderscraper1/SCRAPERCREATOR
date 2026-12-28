-- Authenticated API contract tests. This runs in a disposable PostgreSQL database.
BEGIN;

-- Auth users are test fixtures provisioned by the trusted SQL runner.
INSERT INTO auth.users (id)
VALUES
  ('10000000-0000-4000-8000-000000000001'),
  ('10000000-0000-4000-8000-000000000002'),
  ('10000000-0000-4000-8000-000000000003'),
  ('10000000-0000-4000-8000-000000000004'),
  ('10000000-0000-4000-8000-000000000005');

-- Registry and connection fixtures are provisioned through the trusted service role.
SET LOCAL ROLE service_role;

INSERT INTO private.agent_principals (agent_key, display_name, role_key)
VALUES
  ('rey-api-test', 'REY API Test', 'coordinator'),
  ('atlas-api-test', 'ATLAS API Test', 'data_architect'),
  ('observer-api-test', 'Observer API Test', 'observer'),
  ('revoked-api-test', 'Revoked API Test', 'coordinator'),
  ('worker-api-test', 'Worker API Test', 'worker');

INSERT INTO private.agent_connections (
  principal_id, auth_user_id, transport_kind, claimed_account_label
)
SELECT p.principal_id, x.user_id, x.transport_kind, x.claimed_label
FROM (
  VALUES
    ('rey-api-test', '10000000-0000-4000-8000-000000000001'::uuid, 'chatgpt_mcp', 'REY claimed account'),
    ('atlas-api-test', '10000000-0000-4000-8000-000000000002'::uuid, 'api_agent', 'ATLAS API runtime'),
    ('observer-api-test', '10000000-0000-4000-8000-000000000003'::uuid, 'chatgpt_mcp', 'Observer account'),
    ('revoked-api-test', '10000000-0000-4000-8000-000000000004'::uuid, 'browser_automation', 'Revoked runtime'),
    ('worker-api-test', '10000000-0000-4000-8000-000000000005'::uuid, 'human_operator', 'Worker account')
) AS x(agent_key, user_id, transport_kind, claimed_label)
JOIN private.agent_principals AS p ON p.agent_key = x.agent_key;

UPDATE private.agent_connections
SET status = 'revoked',
    revoked_at = clock_timestamp()
WHERE auth_user_id = '10000000-0000-4000-8000-000000000004';

INSERT INTO private.agent_continuity_state (project_key)
VALUES ('scrapercreator')
ON CONFLICT (project_key) DO NOTHING;

INSERT INTO private.agent_continuity_tasks (
  project_key, task_id, title, status, priority, objective,
  acceptance_gate, next_action, dependencies, source_refs
)
VALUES
  (
    'scrapercreator', 'SC-API-LEASE-TEST-1', 'API lease test task one',
    'queued', 1, 'Test authenticated lease and fencing.',
    'Claim, write, complete and reclaim must preserve attribution.',
    'Claim the task through the authenticated RPC.',
    ARRAY[]::text[], jsonb_build_object('test', 'api-lease-1')
  ),
  (
    'scrapercreator', 'SC-API-LEASE-TEST-2', 'API lease test task two',
    'queued', 2, 'Test independent task leases and explicit release.',
    'A released lease is claimable with a greater generation.',
    'Claim and release from separate agent identities.',
    ARRAY[]::text[], jsonb_build_object('test', 'api-lease-2')
  ),
  (
    'scrapercreator', 'SC-API-WORKER-CANNOT-ACCEPT', 'Worker must not self-accept',
    'queued', 3, 'Verify workers can submit evidence but cannot accept tasks.',
    'Only coordinator acceptance may set completed.',
    'Claim, append evidence, then attempt a forbidden completion.',
    ARRAY[]::text[], jsonb_build_object('test', 'worker-acceptance-boundary')
  ),
  (
    'scrapercreator', 'SC-API-WORKER-DEPENDENT-CHILD', 'Child task waits for coordinator acceptance',
    'queued', 4, 'Verify submitted work does not unlock dependencies.',
    'Only the completed parent makes this task claimable.',
    'Wait for coordinator acceptance of the parent task.',
    ARRAY['SC-API-WORKER-CANNOT-ACCEPT']::text[], jsonb_build_object('test', 'submitted-is-not-accepted')
  );

RESET ROLE;
SET LOCAL ROLE authenticated;

DO $body$
DECLARE
  v_whoami jsonb;
  v_packet jsonb;
  v_claimable jsonb;
  v_claim jsonb;
  v_replay jsonb;
  v_atlas_claim jsonb;
  v_renew jsonb;
  v_event jsonb;
  v_checkpoint jsonb;
  v_checkpoint_read jsonb;
  v_status jsonb;
  v_lease_manifest jsonb;
  v_lease_manifest_part jsonb;
  v_lease_manifest_final jsonb;
  v_lease_review jsonb;
  v_lease_report_batch_id uuid;
  v_worker_claim jsonb;
  v_worker_task jsonb;
  v_worker_event jsonb;
  v_worker_status jsonb;
  v_worker_manifest jsonb;
  v_worker_manifest_part jsonb;
  v_worker_manifest_final jsonb;
  v_worker_review jsonb;
  v_worker_report_batch_id uuid;
  v_reclaim jsonb;
  v_release jsonb;
  v_event_id uuid;
  v_generation bigint;
  v_count integer;
  v_actor_function_source text;
BEGIN
  -- The SECURITY DEFINER owner is a dedicated non-login role that cannot bypass RLS.
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_roles
    WHERE rolname = 'agent_gateway_owner'
      AND rolcanlogin = false
      AND rolbypassrls = false
  ) THEN
    RAISE EXCEPTION 'agent_gateway_owner must be NOLOGIN and NOBYPASSRLS';
  END IF;

  -- On Supabase managed Postgres, postgres must be able to SET ROLE to the
  -- function owner for ALTER FUNCTION OWNER, but must not inherit its ACLs.
  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_auth_members AS m
    WHERE m.roleid = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'agent_gateway_owner')
      AND m.member = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'postgres')
      AND m.set_option = true
      AND m.inherit_option = false
  ) THEN
    RAISE EXCEPTION 'postgres must have SET-only (non-inheriting) membership in agent_gateway_owner';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_proc AS p
    WHERE p.oid = 'public.agent_whoami()'::regprocedure
      AND p.prosecdef = true
      AND p.proowner = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'agent_gateway_owner')
  ) THEN
    RAISE EXCEPTION 'public RPC must be SECURITY DEFINER owned by agent_gateway_owner';
  END IF;

  -- Inspect pg_catalog rather than resolving a private-schema regprocedure as authenticated.
  SELECT p.prosrc
  INTO v_actor_function_source
  FROM pg_catalog.pg_proc AS p
  JOIN pg_catalog.pg_namespace AS n ON n.oid = p.pronamespace
  WHERE n.nspname = 'private'
    AND p.proname = 'agent_actor_context'
    AND p.pronargs = 0;

  IF v_actor_function_source IS NULL
     OR v_actor_function_source NOT LIKE '%current_setting(''request.jwt.claim.sub'', true)%'
     OR v_actor_function_source NOT LIKE '%current_setting(''request.jwt.claims'', true)%'
     OR v_actor_function_source LIKE '%auth.uid()%' THEN
    RAISE EXCEPTION 'gateway identity must support both legacy and current PostgREST JWT claim settings without auth schema access';
  END IF;

  -- RLS must authorize the gateway function owner, not let it bypass the policies.
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_policies
    WHERE schemaname = 'private'
      AND tablename = 'agent_connections'
      AND policyname = 'agent_gateway_owner_select'
      AND 'agent_gateway_owner' = ANY(roles)
  ) THEN
    RAISE EXCEPTION 'gateway-owner connection lookup RLS policy is missing';
  END IF;

  IF has_schema_privilege('agent_gateway_owner', 'private', 'CREATE')
     OR has_schema_privilege('agent_gateway_owner', 'public', 'CREATE') THEN
    RAISE EXCEPTION 'gateway function owner must not retain schema CREATE privileges';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_catalog.pg_auth_members AS m
    WHERE m.member = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'agent_gateway_owner')
  ) THEN
    RAISE EXCEPTION 'gateway function owner must not inherit membership in other roles';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_catalog.pg_auth_members AS m
    JOIN pg_catalog.pg_roles AS member_role ON member_role.oid = m.member
    WHERE m.roleid = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'agent_gateway_owner')
      AND member_role.rolname IN ('anon','authenticated','service_role','authenticator')
  ) THEN
    RAISE EXCEPTION 'application/API roles must not be able to SET ROLE to agent_gateway_owner';
  END IF;

  -- ACL contract: only authenticated users can execute the public facade.
  IF NOT has_function_privilege('authenticated', 'public.agent_whoami()', 'EXECUTE')
     OR has_function_privilege('anon', 'public.agent_whoami()', 'EXECUTE') THEN
    RAISE EXCEPTION 'agent_whoami must be executable by authenticated only';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.agent_read_checkpoint(bigint)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.agent_read_checkpoint(bigint)', 'EXECUTE') THEN
    RAISE EXCEPTION 'agent_read_checkpoint must be executable by authenticated only';
  END IF;
  -- Resolve relation OIDs through pg_catalog: authenticated deliberately has no
  -- USAGE on private, so casting private.table names to regclass would itself fail.
  IF EXISTS (
    SELECT 1
    FROM pg_catalog.pg_class AS c
    JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
    WHERE n.nspname = 'private'
      AND c.relname IN ('agent_connections','agent_task_leases','agent_activity_log')
      AND (
        has_table_privilege('authenticated', c.oid, 'SELECT')
        OR has_table_privilege('authenticated', c.oid, 'INSERT')
        OR has_table_privilege('authenticated', c.oid, 'UPDATE')
        OR has_table_privilege('authenticated', c.oid, 'DELETE')
      )
  ) THEN
    RAISE EXCEPTION 'authenticated clients must not have direct registry table privileges';
  END IF;

  -- REY: validate the current PostgREST JSON-claims format used by Supabase.
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', '10000000-0000-4000-8000-000000000001')::text,
    true
  );
  v_whoami := public.agent_whoami();
  IF v_whoami->'principal'->>'agent_key' IS DISTINCT FROM 'rey-api-test'
     OR v_whoami->'connection'->>'transport_kind' IS DISTINCT FROM 'chatgpt_mcp'
     OR v_whoami->'connection'->>'claimed_account_label' IS DISTINCT FROM 'REY claimed account' THEN
    RAISE EXCEPTION 'agent_whoami returned a wrong or unbound identity';
  END IF;
  IF NOT (v_whoami->'capabilities' ? 'task.status.accept') THEN
    RAISE EXCEPTION 'coordinator must receive the task.status.accept capability';
  END IF;

  v_packet := public.agent_startup_packet('SC-API-LEASE-TEST-1');
  IF v_packet->>'found' IS DISTINCT FROM 'true'
     OR v_packet->'task'->>'task_id' IS DISTINCT FROM 'SC-API-LEASE-TEST-1'
     OR octet_length(v_packet::text) > 4096 THEN
    RAISE EXCEPTION 'authenticated startup packet is missing, mis-scoped or oversized';
  END IF;

  v_claimable := public.agent_list_claimable_tasks(10);
  IF NOT (v_claimable @> '[{"task_id":"SC-API-LEASE-TEST-1"}]'::jsonb)
     OR NOT (v_claimable @> '[{"task_id":"SC-API-LEASE-TEST-2"}]'::jsonb) THEN
    RAISE EXCEPTION 'claimable task listing omitted eligible tasks';
  END IF;

  v_claim := public.agent_claim_task(
    'SC-API-LEASE-TEST-1',
    '20000000-0000-4000-8000-000000000001'
  );
  v_generation := (v_claim->>'lease_generation')::bigint;
  IF v_claim->>'claimed' IS DISTINCT FROM 'true' OR v_generation <> 1 THEN
    RAISE EXCEPTION 'first claim should succeed with fencing generation 1';
  END IF;

  -- Same request ID + same payload returns byte-for-byte the first result.
  v_replay := public.agent_claim_task(
    'SC-API-LEASE-TEST-1',
    '20000000-0000-4000-8000-000000000001'
  );
  IF v_replay IS DISTINCT FROM v_claim THEN
    RAISE EXCEPTION 'idempotent retry did not return the original claim result';
  END IF;

  -- Same request ID with a different payload is rejected, not silently replayed.
  BEGIN
    PERFORM public.agent_claim_task(
      'SC-API-LEASE-TEST-2',
      '20000000-0000-4000-8000-000000000001'
    );
    RAISE EXCEPTION 'same request ID with changed task payload must fail';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  -- ATLAS is a different auth subject and connection. It cannot take REY's live lease.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000002', true);
  v_whoami := public.agent_whoami();
  IF v_whoami->'principal'->>'agent_key' IS DISTINCT FROM 'atlas-api-test'
     OR v_whoami->'connection'->>'transport_kind' IS DISTINCT FROM 'api_agent' THEN
    RAISE EXCEPTION 'second connection did not resolve to its own identity';
  END IF;

  BEGIN
    PERFORM public.agent_claim_task(
      'SC-API-LEASE-TEST-1',
      '20000000-0000-4000-8000-000000000002'
    );
    RAISE EXCEPTION 'second active connection must not take the first connection lease';
  EXCEPTION WHEN SQLSTATE '55P03' THEN
    NULL;
  END;

  v_atlas_claim := public.agent_claim_task(
    'SC-API-LEASE-TEST-2',
    '20000000-0000-4000-8000-000000000003'
  );
  IF (v_atlas_claim->>'lease_generation')::bigint <> 1 THEN
    RAISE EXCEPTION 'ATLAS should claim an independent task at generation 1';
  END IF;

  v_release := public.agent_release_task_lease(
    'SC-API-LEASE-TEST-2',
    1,
    '20000000-0000-4000-8000-000000000004'
  );
  IF v_release->>'released' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'explicit lease release did not succeed';
  END IF;

  -- REY can now reclaim the released slot, but must receive a greater fencing generation.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000001', true);
  v_reclaim := public.agent_claim_task(
    'SC-API-LEASE-TEST-2',
    '20000000-0000-4000-8000-000000000005'
  );
  IF (v_reclaim->>'lease_generation')::bigint <> 2 THEN
    RAISE EXCEPTION 'reclaim after release must increment the fencing generation';
  END IF;

  -- Renew REY's first lease and add a task-scoped event.
  v_renew := public.agent_renew_task_lease(
    'SC-API-LEASE-TEST-1',
    v_generation,
    '20000000-0000-4000-8000-000000000006'
  );
  IF v_renew->>'renewed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'lease renewal failed';
  END IF;

  v_event := public.agent_append_event(
    'progress',
    'Authenticated actor appended a task-scoped progress event.',
    jsonb_build_object('test_case', 'attributed-write'),
    'SC-API-LEASE-TEST-1',
    v_generation,
    jsonb_build_object('source', 'isolated-regression'),
    ARRAY['identity', 'lease', 'attribution'],
    '20000000-0000-4000-8000-000000000007'
  );
  v_event_id := (v_event->>'event_id')::uuid;
  IF v_event->>'created' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'task-scoped event was not created';
  END IF;

  v_event := public.agent_read_event(v_event_id);
  IF v_event->>'summary' IS DISTINCT FROM 'Authenticated actor appended a task-scoped progress event.'
     OR v_event->'details'->>'test_case' IS DISTINCT FROM 'attributed-write' THEN
    RAISE EXCEPTION 'event read-back did not preserve the appended data';
  END IF;

  v_checkpoint := public.agent_save_checkpoint(
    jsonb_build_object(
      'active_task_id', 'SC-API-LEASE-TEST-1',
      'status', 'handoff',
      'summary', 'Checkpoint saved through authenticated agent RPC.',
      'next_action', 'Verify lease generation and continue assigned work.',
      'completed_since_last', 'Created an attributed progress event.',
      'blockers', '[]'::jsonb,
      'open_loops', '[]'::jsonb,
      'project_snapshot', jsonb_build_object('test', 'shared-brain-api'),
      'source_refs', jsonb_build_object('event_id', v_event_id)
    ),
    v_generation,
    '20000000-0000-4000-8000-000000000008'
  );
  IF v_checkpoint->>'saved' IS DISTINCT FROM 'true'
     OR v_checkpoint->>'status' IS DISTINCT FROM 'handoff' THEN
    RAISE EXCEPTION 'authenticated checkpoint write did not succeed';
  END IF;

  v_checkpoint_read := public.agent_read_checkpoint((v_checkpoint->>'checkpoint_id')::bigint);
  IF v_checkpoint_read->>'checkpoint_id' IS DISTINCT FROM v_checkpoint->>'checkpoint_id'
     OR v_checkpoint_read->>'summary' IS DISTINCT FROM 'Checkpoint saved through authenticated agent RPC.'
     OR v_checkpoint_read->>'active_task_id' IS DISTINCT FROM 'SC-API-LEASE-TEST-1'
     OR v_checkpoint_read->'source_refs'->>'event_id' IS DISTINCT FROM v_event_id::text THEN
    RAISE EXCEPTION 'authenticated checkpoint read-back did not preserve the exact checkpoint';
  END IF;

  v_lease_report_batch_id := '31000000-0000-4000-8000-000000000001';
  v_lease_manifest := public.agent_start_or_resume_report_batch(
    'SC-API-LEASE-TEST-1',
    v_generation,
    v_lease_report_batch_id,
    1,
    'Authenticated API lease test report.',
    'Coordinator must review the manifest-backed report.',
    'submitted',
    '20000000-0000-4000-8000-000000000020'
  );
  IF v_lease_manifest->>'status' IS DISTINCT FROM 'receiving'
     OR v_lease_manifest->>'lease_generation' IS DISTINCT FROM v_generation::text THEN
    RAISE EXCEPTION 'lease report manifest did not bind to the first REY lease: %',v_lease_manifest;
  END IF;

  v_lease_manifest_part := public.agent_append_report_batch_part(
    'SC-API-LEASE-TEST-1',
    v_generation,
    v_lease_report_batch_id,
    1,
    1,
    'Authenticated API lease test report.',
    '20000000-0000-4000-8000-000000000021'
  );
  IF v_lease_manifest_part->>'saved' IS DISTINCT FROM 'true'
     OR v_lease_manifest_part->>'part_sha256' !~ '^[0-9a-f]{64}

  -- A released or superseded fencing token cannot append another write.
  BEGIN
    PERFORM public.agent_append_event(
      'progress',
      'This stale lease write must be rejected.',
      '{}'::jsonb,
      'SC-API-LEASE-TEST-1',
      v_generation,
      '{}'::jsonb,
      ARRAY[]::text[],
      '20000000-0000-4000-8000-000000000010'
    );
    RAISE EXCEPTION 'stale lease must not authorize a write';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;

  -- Worker can update execution state and read shared project memory, but cannot accept its own task.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000005', true);
  v_whoami := public.agent_whoami();
  IF v_whoami->'principal'->>'agent_key' IS DISTINCT FROM 'worker-api-test'
     OR NOT (v_whoami->'capabilities' ? 'task.status.update')
     OR (v_whoami->'capabilities' ? 'task.status.accept') THEN
    RAISE EXCEPTION 'worker capability set must allow operational updates but deny acceptance';
  END IF;

  v_worker_claim := public.agent_claim_task(
    'SC-API-WORKER-CANNOT-ACCEPT',
    '20000000-0000-4000-8000-000000000012'
  );
  IF v_worker_claim->>'claimed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'worker must be able to claim its own operational task';
  END IF;

  v_worker_event := public.agent_append_event(
    'progress',
    'Worker submitted evidence before coordinator review.',
    jsonb_build_object('report','Example worker report','submitted_via','contract_test'),
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint,
    '{}'::jsonb,
    ARRAY['test','report'],
    '20000000-0000-4000-8000-000000000013'
  );
  IF v_worker_event->>'created' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'worker report evidence was not recorded';
  END IF;

  -- New report submissions must use a durable manifest. The legacy append above
  -- remains covered, but it is not enough to authorize the submitted transition.
  v_worker_report_batch_id := '30000000-0000-4000-8000-000000000001';

  v_worker_manifest := public.agent_start_or_resume_report_batch(
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint,
    v_worker_report_batch_id,
    1,
    'Worker submitted evidence before coordinator review.',
    'REY must review the worker report.',
    'submitted',
    '20000000-0000-4000-8000-000000000018'
  );
  IF v_worker_manifest->>'status' IS DISTINCT FROM 'receiving'
     OR v_worker_manifest->>'lease_generation' IS DISTINCT FROM v_worker_claim->>'lease_generation' THEN
    RAISE EXCEPTION 'worker report manifest was not bound to its current lease: %', v_worker_manifest;
  END IF;

  v_worker_manifest_part := public.agent_append_report_batch_part(
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint,
    v_worker_report_batch_id,
    1,
    1,
    'Worker submitted evidence before coordinator review.',
    '20000000-0000-4000-8000-000000000019'
  );
  IF v_worker_manifest_part->>'saved' IS DISTINCT FROM 'true'
     OR v_worker_manifest_part->>'part_sha256' !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'worker report manifest part was not stored with a server-calculated SHA-256';
  END IF;

  v_worker_manifest_final := public.agent_finalize_report_batch(
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint,
    v_worker_report_batch_id,
    '20000000-0000-4000-8000-00000000001a'
  );
  IF v_worker_manifest_final->>'status' IS DISTINCT FROM 'complete'
     OR v_worker_manifest_final->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_worker_manifest_final->>'lease_generation' IS DISTINCT FROM v_worker_claim->>'lease_generation' THEN
    RAISE EXCEPTION 'worker report manifest did not finalize with its lease and SHA-256: %', v_worker_manifest_final;
  END IF;

  v_worker_manifest_final := public.agent_get_active_report_batch(
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint
  );
  IF v_worker_manifest_final->>'found' IS DISTINCT FROM 'true'
     OR v_worker_manifest_final->>'status' IS DISTINCT FROM 'complete'
     OR v_worker_manifest_final->>'target_status' IS DISTINCT FROM 'submitted'
     OR v_worker_manifest_final->>'lease_generation' IS DISTINCT FROM v_worker_claim->>'lease_generation' THEN
    RAISE EXCEPTION 'active report manifest readback is not complete and bound to this lease: %', v_worker_manifest_final;
  END IF;

  BEGIN
    v_worker_status := public.agent_update_task_status(
      'SC-API-WORKER-CANNOT-ACCEPT',
      'submitted',
      NULL,
      (v_worker_claim->>'lease_generation')::bigint,
      '20000000-0000-4000-8000-00000000001b'
    );
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'worker submitted transition failed (SQLSTATE %): %; manifest readback=%',
      SQLSTATE, SQLERRM, v_worker_manifest_final;
  END;

  IF v_worker_status->>'status' IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'worker could not submit its task for coordinator review';
  END IF;

  BEGIN
    PERFORM public.agent_update_task_status(
      'SC-API-WORKER-CANNOT-ACCEPT',
      'completed',
      NULL,
      NULL,
      '20000000-0000-4000-8000-000000000016'
    );
    RAISE EXCEPTION 'worker must not complete/accept its own submitted task';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  v_worker_task := public.agent_read_task('SC-API-WORKER-CANNOT-ACCEPT');
  IF v_worker_task->>'status' IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'denied worker acceptance must leave the task submitted';
  END IF;

  -- A submitted dependency must remain unavailable until REY accepts it.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000001', true);
  v_claimable := public.agent_list_claimable_tasks(20);
  IF v_claimable @> '[{"task_id":"SC-API-WORKER-DEPENDENT-CHILD"}]'::jsonb THEN
    RAISE EXCEPTION 'submitted work must not unlock dependent tasks';
  END IF;

  v_worker_review := public.agent_review_submitted_task(
    'SC-API-WORKER-CANNOT-ACCEPT',
    v_worker_report_batch_id,
    'accept',
    NULL,
    '20000000-0000-4000-8000-00000000001c'
  );
  IF v_worker_review->>'status' IS DISTINCT FROM 'completed'
     OR v_worker_review->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_worker_review->>'report_sha256' IS DISTINCT FROM v_worker_manifest_final->>'total_sha256' THEN
    RAISE EXCEPTION 'coordinator could not accept the manifest-backed worker report: %', v_worker_review;
  END IF;
  v_status := v_worker_review;
  IF v_status->>'status' IS DISTINCT FROM 'completed' THEN
    RAISE EXCEPTION 'coordinator could not accept the submitted worker task without taking its lease';
  END IF;

  v_claimable := public.agent_list_claimable_tasks(20);
  IF NOT (v_claimable @> '[{"task_id":"SC-API-WORKER-DEPENDENT-CHILD"}]'::jsonb) THEN
    RAISE EXCEPTION 'coordinator acceptance did not unlock the dependent task';
  END IF;

  -- memory.read is deliberately project-wide: workers collaborate through shared memory.
  v_event := public.agent_read_event(v_event_id);
  IF v_event->>'event_id' IS DISTINCT FROM v_event_id::text THEN
    RAISE EXCEPTION 'worker with memory.read must be able to read shared project events';
  END IF;

  -- Observer can read but must not write.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000003', true);
  v_whoami := public.agent_whoami();
  IF v_whoami->'principal'->>'role_key' IS DISTINCT FROM 'observer' THEN
    RAISE EXCEPTION 'observer role was not assigned';
  END IF;
  BEGIN
    PERFORM public.agent_append_event(
      'progress',
      'Observer write must be rejected.',
      '{}'::jsonb,
      NULL,
      NULL,
      '{}'::jsonb,
      ARRAY[]::text[],
      '20000000-0000-4000-8000-000000000011'
    );
    RAISE EXCEPTION 'observer role must not append events';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  -- A revoked identity is rejected on the next request.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000004', true);
  BEGIN
    PERFORM public.agent_whoami();
    RAISE EXCEPTION 'revoked connection must not authenticate';
  EXCEPTION WHEN SQLSTATE '28000' THEN
    NULL;
  END;
END;
$body$;

RESET ROLE;
SET LOCAL ROLE service_role;

DO $audit$
DECLARE
  v_count integer;
BEGIN
  SELECT count(*) INTO v_count
  FROM private.agent_activity_log
  WHERE request_id = '20000000-0000-4000-8000-000000000007'
    AND action = 'agent_append_event'
    AND outcome = 'success'
    AND task_id = 'SC-API-LEASE-TEST-1';

  IF v_count <> 1 THEN
    RAISE EXCEPTION 'expected exactly one attributed event write, found %', v_count;
  END IF;

  SELECT count(*) INTO v_count
  FROM private.agent_activity_log
  WHERE connection_id = (
    SELECT connection_id FROM private.agent_connections
    WHERE auth_user_id = '10000000-0000-4000-8000-000000000001'
  )
    AND request_id = '20000000-0000-4000-8000-000000000001'
    AND action = 'agent_claim_task';

  IF v_count <> 1 THEN
    RAISE EXCEPTION 'idempotent claim retry duplicated the activity entry';
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.agent_write_requests
    WHERE request_id = '20000000-0000-4000-8000-000000000007'
      AND status <> 'completed'
  ) THEN
    RAISE EXCEPTION 'completed API write request was not committed with its action';
  END IF;
END;
$audit$;

ROLLBACK;
 THEN
    RAISE EXCEPTION 'lease report manifest part did not persist with a server SHA-256';
  END IF;

  v_lease_manifest_final := public.agent_finalize_report_batch(
    'SC-API-LEASE-TEST-1',
    v_generation,
    v_lease_report_batch_id,
    '20000000-0000-4000-8000-000000000022'
  );
  IF v_lease_manifest_final->>'status' IS DISTINCT FROM 'complete'
     OR v_lease_manifest_final->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_lease_manifest_final->>'lease_generation' IS DISTINCT FROM v_generation::text THEN
    RAISE EXCEPTION 'lease report manifest did not finalize with the correct fencing generation: %',v_lease_manifest_final;
  END IF;

  v_status := public.agent_update_task_status(
    'SC-API-LEASE-TEST-1',
    'submitted',
    NULL,
    v_generation,
    '20000000-0000-4000-8000-000000000023'
  );
  IF v_status->>'updated' IS DISTINCT FROM 'true'
     OR v_status->>'status' IS DISTINCT FROM 'submitted'
     OR v_status->>'report_sha256' IS DISTINCT FROM v_lease_manifest_final->>'total_sha256' THEN
    RAISE EXCEPTION 'manifest-backed worker submission state did not succeed: %',v_status;
  END IF;

  v_lease_review := public.agent_review_submitted_task(
    'SC-API-LEASE-TEST-1',
    v_lease_report_batch_id,
    'accept',
    NULL,
    '20000000-0000-4000-8000-000000000024'
  );
  IF v_lease_review->>'status' IS DISTINCT FROM 'completed'
     OR v_lease_review->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_lease_review->>'report_sha256' IS DISTINCT FROM v_lease_manifest_final->>'total_sha256' THEN
    RAISE EXCEPTION 'coordinator acceptance of the manifest-backed lease report did not succeed: %',v_lease_review;
  END IF;

  -- A released or superseded fencing token cannot append another write.
  BEGIN
    PERFORM public.agent_append_event(
      'progress',
      'This stale lease write must be rejected.',
      '{}'::jsonb,
      'SC-API-LEASE-TEST-1',
      v_generation,
      '{}'::jsonb,
      ARRAY[]::text[],
      '20000000-0000-4000-8000-000000000010'
    );
    RAISE EXCEPTION 'stale lease must not authorize a write';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;

  -- Worker can update execution state and read shared project memory, but cannot accept its own task.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000005', true);
  v_whoami := public.agent_whoami();
  IF v_whoami->'principal'->>'agent_key' IS DISTINCT FROM 'worker-api-test'
     OR NOT (v_whoami->'capabilities' ? 'task.status.update')
     OR (v_whoami->'capabilities' ? 'task.status.accept') THEN
    RAISE EXCEPTION 'worker capability set must allow operational updates but deny acceptance';
  END IF;

  v_worker_claim := public.agent_claim_task(
    'SC-API-WORKER-CANNOT-ACCEPT',
    '20000000-0000-4000-8000-000000000012'
  );
  IF v_worker_claim->>'claimed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'worker must be able to claim its own operational task';
  END IF;

  v_worker_event := public.agent_append_event(
    'progress',
    'Worker submitted evidence before coordinator review.',
    jsonb_build_object('report','Example worker report','submitted_via','contract_test'),
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint,
    '{}'::jsonb,
    ARRAY['test','report'],
    '20000000-0000-4000-8000-000000000013'
  );
  IF v_worker_event->>'created' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'worker report evidence was not recorded';
  END IF;

  -- New report submissions must use a durable manifest. The legacy append above
  -- remains covered, but it is not enough to authorize the submitted transition.
  v_worker_report_batch_id := '30000000-0000-4000-8000-000000000001';

  v_worker_manifest := public.agent_start_or_resume_report_batch(
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint,
    v_worker_report_batch_id,
    1,
    'Worker submitted evidence before coordinator review.',
    'REY must review the worker report.',
    'submitted',
    '20000000-0000-4000-8000-000000000018'
  );
  IF v_worker_manifest->>'status' IS DISTINCT FROM 'receiving'
     OR v_worker_manifest->>'lease_generation' IS DISTINCT FROM v_worker_claim->>'lease_generation' THEN
    RAISE EXCEPTION 'worker report manifest was not bound to its current lease: %', v_worker_manifest;
  END IF;

  v_worker_manifest_part := public.agent_append_report_batch_part(
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint,
    v_worker_report_batch_id,
    1,
    1,
    'Worker submitted evidence before coordinator review.',
    '20000000-0000-4000-8000-000000000019'
  );
  IF v_worker_manifest_part->>'saved' IS DISTINCT FROM 'true'
     OR v_worker_manifest_part->>'part_sha256' !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'worker report manifest part was not stored with a server-calculated SHA-256';
  END IF;

  v_worker_manifest_final := public.agent_finalize_report_batch(
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint,
    v_worker_report_batch_id,
    '20000000-0000-4000-8000-00000000001a'
  );
  IF v_worker_manifest_final->>'status' IS DISTINCT FROM 'complete'
     OR v_worker_manifest_final->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_worker_manifest_final->>'lease_generation' IS DISTINCT FROM v_worker_claim->>'lease_generation' THEN
    RAISE EXCEPTION 'worker report manifest did not finalize with its lease and SHA-256: %', v_worker_manifest_final;
  END IF;

  v_worker_manifest_final := public.agent_get_active_report_batch(
    'SC-API-WORKER-CANNOT-ACCEPT',
    (v_worker_claim->>'lease_generation')::bigint
  );
  IF v_worker_manifest_final->>'found' IS DISTINCT FROM 'true'
     OR v_worker_manifest_final->>'status' IS DISTINCT FROM 'complete'
     OR v_worker_manifest_final->>'target_status' IS DISTINCT FROM 'submitted'
     OR v_worker_manifest_final->>'lease_generation' IS DISTINCT FROM v_worker_claim->>'lease_generation' THEN
    RAISE EXCEPTION 'active report manifest readback is not complete and bound to this lease: %', v_worker_manifest_final;
  END IF;

  BEGIN
    v_worker_status := public.agent_update_task_status(
      'SC-API-WORKER-CANNOT-ACCEPT',
      'submitted',
      NULL,
      (v_worker_claim->>'lease_generation')::bigint,
      '20000000-0000-4000-8000-00000000001b'
    );
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'worker submitted transition failed (SQLSTATE %): %; manifest readback=%',
      SQLSTATE, SQLERRM, v_worker_manifest_final;
  END;

  IF v_worker_status->>'status' IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'worker could not submit its task for coordinator review';
  END IF;

  BEGIN
    PERFORM public.agent_update_task_status(
      'SC-API-WORKER-CANNOT-ACCEPT',
      'completed',
      NULL,
      NULL,
      '20000000-0000-4000-8000-000000000016'
    );
    RAISE EXCEPTION 'worker must not complete/accept its own submitted task';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  v_worker_task := public.agent_read_task('SC-API-WORKER-CANNOT-ACCEPT');
  IF v_worker_task->>'status' IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'denied worker acceptance must leave the task submitted';
  END IF;

  -- A submitted dependency must remain unavailable until REY accepts it.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000001', true);
  v_claimable := public.agent_list_claimable_tasks(20);
  IF v_claimable @> '[{"task_id":"SC-API-WORKER-DEPENDENT-CHILD"}]'::jsonb THEN
    RAISE EXCEPTION 'submitted work must not unlock dependent tasks';
  END IF;

  v_worker_review := public.agent_review_submitted_task(
    'SC-API-WORKER-CANNOT-ACCEPT',
    v_worker_report_batch_id,
    'accept',
    NULL,
    '20000000-0000-4000-8000-00000000001c'
  );
  IF v_worker_review->>'status' IS DISTINCT FROM 'completed'
     OR v_worker_review->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_worker_review->>'report_sha256' IS DISTINCT FROM v_worker_manifest_final->>'total_sha256' THEN
    RAISE EXCEPTION 'coordinator could not accept the manifest-backed worker report: %', v_worker_review;
  END IF;
  v_status := v_worker_review;
  IF v_status->>'status' IS DISTINCT FROM 'completed' THEN
    RAISE EXCEPTION 'coordinator could not accept the submitted worker task without taking its lease';
  END IF;

  v_claimable := public.agent_list_claimable_tasks(20);
  IF NOT (v_claimable @> '[{"task_id":"SC-API-WORKER-DEPENDENT-CHILD"}]'::jsonb) THEN
    RAISE EXCEPTION 'coordinator acceptance did not unlock the dependent task';
  END IF;

  -- memory.read is deliberately project-wide: workers collaborate through shared memory.
  v_event := public.agent_read_event(v_event_id);
  IF v_event->>'event_id' IS DISTINCT FROM v_event_id::text THEN
    RAISE EXCEPTION 'worker with memory.read must be able to read shared project events';
  END IF;

  -- Observer can read but must not write.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000003', true);
  v_whoami := public.agent_whoami();
  IF v_whoami->'principal'->>'role_key' IS DISTINCT FROM 'observer' THEN
    RAISE EXCEPTION 'observer role was not assigned';
  END IF;
  BEGIN
    PERFORM public.agent_append_event(
      'progress',
      'Observer write must be rejected.',
      '{}'::jsonb,
      NULL,
      NULL,
      '{}'::jsonb,
      ARRAY[]::text[],
      '20000000-0000-4000-8000-000000000011'
    );
    RAISE EXCEPTION 'observer role must not append events';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  -- A revoked identity is rejected on the next request.
  PERFORM set_config('request.jwt.claim.sub', '10000000-0000-4000-8000-000000000004', true);
  BEGIN
    PERFORM public.agent_whoami();
    RAISE EXCEPTION 'revoked connection must not authenticate';
  EXCEPTION WHEN SQLSTATE '28000' THEN
    NULL;
  END;
END;
$body$;

RESET ROLE;
SET LOCAL ROLE service_role;

DO $audit$
DECLARE
  v_count integer;
BEGIN
  SELECT count(*) INTO v_count
  FROM private.agent_activity_log
  WHERE request_id = '20000000-0000-4000-8000-000000000007'
    AND action = 'agent_append_event'
    AND outcome = 'success'
    AND task_id = 'SC-API-LEASE-TEST-1';

  IF v_count <> 1 THEN
    RAISE EXCEPTION 'expected exactly one attributed event write, found %', v_count;
  END IF;

  SELECT count(*) INTO v_count
  FROM private.agent_activity_log
  WHERE connection_id = (
    SELECT connection_id FROM private.agent_connections
    WHERE auth_user_id = '10000000-0000-4000-8000-000000000001'
  )
    AND request_id = '20000000-0000-4000-8000-000000000001'
    AND action = 'agent_claim_task';

  IF v_count <> 1 THEN
    RAISE EXCEPTION 'idempotent claim retry duplicated the activity entry';
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.agent_write_requests
    WHERE request_id = '20000000-0000-4000-8000-000000000007'
      AND status <> 'completed'
  ) THEN
    RAISE EXCEPTION 'completed API write request was not committed with its action';
  END IF;
END;
$audit$;

ROLLBACK;
