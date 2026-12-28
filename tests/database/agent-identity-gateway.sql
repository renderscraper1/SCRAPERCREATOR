-- Isolated contract tests for the closed-by-default agent identity registry.
-- Run after continuity, thin-bootstrap and agent_identity_gateway migrations.
BEGIN;

INSERT INTO auth.users (id)
VALUES
  ('10000000-0000-4000-8000-000000000001'),
  ('10000000-0000-4000-8000-000000000002'),
  ('10000000-0000-4000-8000-000000000003');

INSERT INTO private.agent_continuity_state (project_key)
VALUES ('scrapercreator')
ON CONFLICT (project_key) DO NOTHING;

INSERT INTO private.agent_continuity_tasks (
  project_key, task_id, title, status, priority, objective,
  acceptance_gate, next_action
)
VALUES (
  'scrapercreator',
  'SC-IDENTITY-REGISTRY-FIXTURE',
  'Identity registry task fixture',
  'queued',
  3,
  'Exercise the task lease foreign key.',
  'Schema invariants pass.',
  'Run isolated database contract tests.'
);

SET LOCAL ROLE service_role;

DO $body$
DECLARE
  v_rey_id uuid;
  v_atlas_id uuid;
  v_rey_connection uuid;
  v_atlas_connection uuid;
  v_capability_count integer;
  v_rls_count integer;
  v_private_tables text[] := ARRAY[
    'agent_roles',
    'agent_role_capabilities',
    'agent_principals',
    'agent_connections',
    'agent_task_leases',
    'agent_write_requests',
    'agent_activity_log'
  ];
  v_table text;
BEGIN
  -- Migration must provision reusable role presets, never live principals or credentials.
  IF (SELECT count(*) FROM private.agent_principals) <> 0
     OR (SELECT count(*) FROM private.agent_connections) <> 0 THEN
    RAISE EXCEPTION 'identity migration must not provision principals or connections';
  END IF;

  SELECT count(*) INTO v_capability_count
  FROM private.agent_role_capabilities;
  IF v_capability_count < 15 THEN
    RAISE EXCEPTION 'expected built-in capability presets, found %', v_capability_count;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM private.agent_role_capabilities
    WHERE role_key = 'observer' AND capability = 'memory.read'
  ) OR EXISTS (
    SELECT 1 FROM private.agent_role_capabilities
    WHERE role_key = 'observer' AND capability <> 'memory.read'
  ) THEN
    RAISE EXCEPTION 'observer must receive only the memory.read capability';
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.agent_role_capabilities
    WHERE capability IN (
      'production.deploy',
      'production.merge',
      'identity.role.manage',
      'identity.credential.manage',
      'distribution.enable'
    )
  ) THEN
    RAISE EXCEPTION 'privileged production/identity/distribution capabilities must not be pre-granted';
  END IF;

  -- Every registry table is private, RLS-enabled, and client roles have no direct access.
  SELECT count(*) INTO v_rls_count
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'private'
    AND c.relname = ANY(v_private_tables)
    AND c.relkind = 'r'
    AND c.relrowsecurity;

  IF v_rls_count <> cardinality(v_private_tables) THEN
    RAISE EXCEPTION 'RLS must be enabled on every identity registry table (% / %)',
      v_rls_count, cardinality(v_private_tables);
  END IF;

  IF has_schema_privilege('anon', 'private', 'USAGE')
     OR has_schema_privilege('authenticated', 'private', 'USAGE') THEN
    RAISE EXCEPTION 'anon/authenticated must not use the private schema in this phase';
  END IF;

  FOREACH v_table IN ARRAY v_private_tables LOOP
    IF has_table_privilege('anon', format('private.%I', v_table), 'SELECT')
       OR has_table_privilege('authenticated', format('private.%I', v_table), 'SELECT')
       OR has_table_privilege('anon', format('private.%I', v_table), 'INSERT')
       OR has_table_privilege('authenticated', format('private.%I', v_table), 'INSERT') THEN
      RAISE EXCEPTION 'client role has direct privilege on private.%', v_table;
    END IF;
  END LOOP;

  IF NOT has_table_privilege('service_role', 'private.agent_principals', 'SELECT')
     OR NOT has_table_privilege('service_role', 'private.agent_connections', 'INSERT')
     OR NOT has_table_privilege('service_role', 'private.agent_task_leases', 'UPDATE')
     OR NOT has_table_privilege('service_role', 'private.agent_write_requests', 'INSERT') THEN
    RAISE EXCEPTION 'service_role is missing required registry management privileges';
  END IF;

  IF NOT has_table_privilege('service_role', 'private.agent_activity_log', 'SELECT')
     OR NOT has_table_privilege('service_role', 'private.agent_activity_log', 'INSERT')
     OR has_table_privilege('service_role', 'private.agent_activity_log', 'UPDATE')
     OR has_table_privilege('service_role', 'private.agent_activity_log', 'DELETE') THEN
    RAISE EXCEPTION 'activity ledger must be readable/appendable but not mutable by service_role';
  END IF;

  INSERT INTO private.agent_principals (agent_key, display_name, role_key)
  VALUES ('rey-regression', 'REY Regression', 'coordinator')
  RETURNING principal_id INTO v_rey_id;

  INSERT INTO private.agent_principals (agent_key, display_name, role_key)
  VALUES ('atlas-regression', 'ATLAS Regression', 'data_architect')
  RETURNING principal_id INTO v_atlas_id;

  -- Each runtime has its own Supabase Auth subject and its own revocable connection.
  INSERT INTO private.agent_connections (
    principal_id, auth_user_id, transport_kind, claimed_account_label
  )
  VALUES (
    v_rey_id, '10000000-0000-4000-8000-000000000001',
    'chatgpt_mcp', 'ChatGPT account A (claimed label only)'
  )
  RETURNING connection_id INTO v_rey_connection;

  INSERT INTO private.agent_connections (
    principal_id, auth_user_id, transport_kind, claimed_account_label
  )
  VALUES (
    v_atlas_id, '10000000-0000-4000-8000-000000000002',
    'api_agent', 'ATLAS API runtime'
  )
  RETURNING connection_id INTO v_atlas_connection;

  IF (SELECT count(*) FROM private.agent_connections
      WHERE connection_id IN (v_rey_connection, v_atlas_connection)) <> 2 THEN
    RAISE EXCEPTION 'independent agent connections were not provisioned';
  END IF;

  -- A claimed account label is not a verified provider identity.
  IF EXISTS (
    SELECT 1 FROM private.agent_connections
    WHERE connection_id = v_rey_connection
      AND (provider_issuer IS NOT NULL OR provider_subject IS NOT NULL OR provider_verified_at IS NOT NULL)
  ) THEN
    RAISE EXCEPTION 'unverified account labels must not populate provider identity fields';
  END IF;

  BEGIN
    INSERT INTO private.agent_connections (
      principal_id, auth_user_id, transport_kind
    )
    VALUES (v_rey_id, '10000000-0000-4000-8000-000000000001', 'chatgpt_mcp');
    RAISE EXCEPTION 'auth_user_id must identify at most one active connection record';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;

  BEGIN
    INSERT INTO private.agent_connections (
      principal_id, auth_user_id, transport_kind, provider_issuer
    )
    VALUES (v_rey_id, '10000000-0000-4000-8000-000000000003', 'chatgpt_mcp', 'https://issuer.example');
    RAISE EXCEPTION 'provider identity claims must be complete and verified';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  BEGIN
    INSERT INTO private.agent_connections (
      principal_id, auth_user_id, transport_kind, status
    )
    VALUES (v_rey_id, '10000000-0000-4000-8000-000000000003', 'chatgpt_mcp', 'revoked');
    RAISE EXCEPTION 'revoked connection must have revoked_at';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  BEGIN
    INSERT INTO private.agent_connections (
      principal_id, auth_user_id, transport_kind
    )
    VALUES (v_rey_id, '10000000-0000-4000-8000-000000000003', 'untrusted_transport');
    RAISE EXCEPTION 'transport_kind must be allowlisted';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  INSERT INTO private.agent_task_leases (
    project_key, task_id, connection_id, lease_generation, heartbeat_at, expires_at
  )
  VALUES (
    'scrapercreator', 'SC-IDENTITY-REGISTRY-FIXTURE',
    v_rey_connection, 1, now(), now() + interval '5 minutes'
  );

  BEGIN
    INSERT INTO private.agent_task_leases (
      project_key, task_id, connection_id, lease_generation, heartbeat_at, expires_at
    )
    VALUES (
      'scrapercreator', 'SC-IDENTITY-REGISTRY-FIXTURE',
      v_atlas_connection, 1, now(), now() + interval '5 minutes'
    );
    RAISE EXCEPTION 'only one current lease slot may exist for a project/task';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;

  BEGIN
    INSERT INTO private.agent_task_leases (
      project_key, task_id, connection_id, lease_generation, heartbeat_at, expires_at
    )
    VALUES (
      'scrapercreator', 'SC-IDENTITY-REGISTRY-FIXTURE',
      v_rey_connection, 0, now(), now() + interval '5 minutes'
    );
    RAISE EXCEPTION 'lease generation must be a positive fencing token';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  INSERT INTO private.agent_write_requests (
    connection_id, request_id, operation, payload_sha256, status,
    response_payload, completed_at
  )
  VALUES (
    v_rey_connection,
    '20000000-0000-4000-8000-000000000001',
    'agent.claim_task',
    repeat('a', 64),
    'completed',
    jsonb_build_object('lease_generation', 1),
    now()
  );

  BEGIN
    INSERT INTO private.agent_write_requests (
      connection_id, request_id, operation, payload_sha256
    )
    VALUES (
      v_rey_connection,
      '20000000-0000-4000-8000-000000000001',
      'agent.claim_task',
      repeat('b', 64)
    );
    RAISE EXCEPTION 'request ID must be unique per connection';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;

  BEGIN
    INSERT INTO private.agent_write_requests (
      connection_id, request_id, operation, payload_sha256
    )
    VALUES (
      v_rey_connection,
      '20000000-0000-4000-8000-000000000002',
      'agent.claim_task',
      'not-a-sha256'
    );
    RAISE EXCEPTION 'request payload hash must be SHA-256 hex';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action,
    project_key, task_id, request_id, outcome, payload_sha256,
    details, source_refs
  )
  VALUES (
    v_rey_id, v_rey_connection, 'chatgpt_mcp', 'agent.claim_task',
    'scrapercreator', 'SC-IDENTITY-REGISTRY-FIXTURE',
    '20000000-0000-4000-8000-000000000001', 'success', repeat('a', 64),
    jsonb_build_object('lease_generation', 1),
    jsonb_build_object('test', 'agent-identity-registry')
  );

  IF NOT EXISTS (
    SELECT 1 FROM private.agent_activity_log
    WHERE connection_id = v_rey_connection
      AND request_id = '20000000-0000-4000-8000-000000000001'
      AND principal_id = v_rey_id
      AND transport_kind = 'chatgpt_mcp'
  ) THEN
    RAISE EXCEPTION 'activity ledger did not preserve actor attribution';
  END IF;
END;
$body$;

ROLLBACK;
