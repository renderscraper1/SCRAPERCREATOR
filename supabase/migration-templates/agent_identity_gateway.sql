-- Authenticated identity registry for independent SCRAPERCREATOR agents.
-- This phase is intentionally closed by default: no authenticated/anon table grants,
-- no public RPCs, no OAuth clients, and no production identity bindings are created.
-- The later write-gateway migration will add the narrowly-scoped authenticated API.

CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon, authenticated;
GRANT USAGE ON SCHEMA private TO service_role;

CREATE TABLE IF NOT EXISTS private.agent_roles (
  role_key text PRIMARY KEY
    CHECK (role_key ~ '^[a-z][a-z0-9_-]{1,63}$'),
  display_name text NOT NULL
    CHECK (length(btrim(display_name)) BETWEEN 1 AND 120),
  description text NOT NULL DEFAULT '',
  enabled boolean NOT NULL DEFAULT true,
  is_system_role boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS private.agent_role_capabilities (
  role_key text NOT NULL
    REFERENCES private.agent_roles(role_key) ON DELETE RESTRICT,
  capability text NOT NULL
    CHECK (capability ~ '^[a-z][a-z0-9_.:-]{1,127}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (role_key, capability)
);

CREATE TABLE IF NOT EXISTS private.agent_principals (
  principal_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  agent_key text NOT NULL UNIQUE
    CHECK (agent_key ~ '^[a-z][a-z0-9_-]{1,63}$'),
  display_name text NOT NULL
    CHECK (length(btrim(display_name)) BETWEEN 1 AND 160),
  role_key text NOT NULL
    REFERENCES private.agent_roles(role_key) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'suspended', 'retired')),
  description text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS agent_principals_role_status_idx
  ON private.agent_principals (role_key, status);

CREATE TABLE IF NOT EXISTS private.agent_connections (
  connection_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  principal_id uuid NOT NULL
    REFERENCES private.agent_principals(principal_id) ON DELETE RESTRICT,
  auth_user_id uuid NOT NULL UNIQUE
    REFERENCES auth.users(id) ON DELETE RESTRICT,
  transport_kind text NOT NULL
    CHECK (transport_kind IN (
      'chatgpt_mcp',
      'api_agent',
      'browser_automation',
      'github_action',
      'human_operator'
    )),
  claimed_account_label text
    CHECK (
      claimed_account_label IS NULL
      OR length(btrim(claimed_account_label)) BETWEEN 1 AND 160
    ),
  provider_issuer text,
  provider_subject text,
  provider_verified_at timestamptz,
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'suspended', 'revoked')),
  created_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz,
  revoked_at timestamptz,
  CONSTRAINT agent_connections_provider_identity_pair_check
    CHECK (
      (provider_issuer IS NULL AND provider_subject IS NULL AND provider_verified_at IS NULL)
      OR
      (
        provider_issuer IS NOT NULL AND length(btrim(provider_issuer)) BETWEEN 1 AND 300
        AND provider_subject IS NOT NULL AND length(btrim(provider_subject)) BETWEEN 1 AND 300
        AND provider_verified_at IS NOT NULL
      )
    ),
  CONSTRAINT agent_connections_revocation_state_check
    CHECK (
      (status = 'revoked' AND revoked_at IS NOT NULL)
      OR (status <> 'revoked' AND revoked_at IS NULL)
    )
);

CREATE INDEX IF NOT EXISTS agent_connections_principal_status_idx
  ON private.agent_connections (principal_id, status);
CREATE INDEX IF NOT EXISTS agent_connections_transport_status_idx
  ON private.agent_connections (transport_kind, status);
CREATE UNIQUE INDEX IF NOT EXISTS agent_connections_verified_provider_subject_uidx
  ON private.agent_connections (provider_issuer, provider_subject)
  WHERE provider_issuer IS NOT NULL AND provider_subject IS NOT NULL;

CREATE TABLE IF NOT EXISTS private.agent_task_leases (
  project_key text NOT NULL,
  task_id text NOT NULL,
  connection_id uuid NOT NULL
    REFERENCES private.agent_connections(connection_id) ON DELETE RESTRICT,
  lease_generation bigint NOT NULL DEFAULT 1
    CHECK (lease_generation > 0),
  claimed_at timestamptz NOT NULL DEFAULT now(),
  heartbeat_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  PRIMARY KEY (project_key, task_id),
  CONSTRAINT agent_task_leases_task_fk
    FOREIGN KEY (project_key, task_id)
    REFERENCES private.agent_continuity_tasks(project_key, task_id)
    ON DELETE RESTRICT,
  CONSTRAINT agent_task_leases_time_order_check
    CHECK (expires_at > heartbeat_at)
);

CREATE INDEX IF NOT EXISTS agent_task_leases_connection_expiry_idx
  ON private.agent_task_leases (connection_id, expires_at);

CREATE TABLE IF NOT EXISTS private.agent_write_requests (
  connection_id uuid NOT NULL
    REFERENCES private.agent_connections(connection_id) ON DELETE RESTRICT,
  request_id uuid NOT NULL,
  operation text NOT NULL
    CHECK (length(btrim(operation)) BETWEEN 1 AND 96),
  payload_sha256 text NOT NULL
    CHECK (payload_sha256 ~ '^[0-9a-f]{64}$'),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'completed', 'failed')),
  response_payload jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(response_payload) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  PRIMARY KEY (connection_id, request_id),
  CONSTRAINT agent_write_requests_completion_check
    CHECK (
      (status = 'pending' AND completed_at IS NULL)
      OR (status IN ('completed', 'failed') AND completed_at IS NOT NULL)
    )
);

CREATE INDEX IF NOT EXISTS agent_write_requests_created_idx
  ON private.agent_write_requests (created_at DESC);

CREATE TABLE IF NOT EXISTS private.agent_activity_log (
  activity_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  principal_id uuid NOT NULL
    REFERENCES private.agent_principals(principal_id) ON DELETE RESTRICT,
  connection_id uuid NOT NULL
    REFERENCES private.agent_connections(connection_id) ON DELETE RESTRICT,
  transport_kind text NOT NULL
    CHECK (transport_kind IN (
      'chatgpt_mcp',
      'api_agent',
      'browser_automation',
      'github_action',
      'human_operator'
    )),
  action text NOT NULL
    CHECK (length(btrim(action)) BETWEEN 1 AND 120),
  project_key text NOT NULL,
  task_id text,
  request_id uuid,
  outcome text NOT NULL
    CHECK (outcome IN ('success', 'denied', 'conflict', 'failure')),
  payload_sha256 text
    CHECK (payload_sha256 IS NULL OR payload_sha256 ~ '^[0-9a-f]{64}$'),
  details jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(details) = 'object'),
  source_refs jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(source_refs) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT agent_activity_log_task_fk
    FOREIGN KEY (project_key, task_id)
    REFERENCES private.agent_continuity_tasks(project_key, task_id)
    ON DELETE RESTRICT
);

CREATE UNIQUE INDEX IF NOT EXISTS agent_activity_log_request_uidx
  ON private.agent_activity_log (connection_id, request_id)
  WHERE request_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS agent_activity_log_principal_recent_idx
  ON private.agent_activity_log (principal_id, created_at DESC);
CREATE INDEX IF NOT EXISTS agent_activity_log_task_recent_idx
  ON private.agent_activity_log (project_key, task_id, created_at DESC);

-- Built-in role presets are capabilities only; no principals or connections are
-- provisioned by this migration. Owner-controlled provisioning is a separate step.
INSERT INTO private.agent_roles (role_key, display_name, description, enabled, is_system_role)
VALUES
  ('coordinator', 'Coordinator', 'Coordinates tasks, shared memory and development workflow.', true, true),
  ('security_auditor', 'Security auditor', 'Audits identity, security boundaries and continuity evidence.', true, true),
  ('data_architect', 'Data architect', 'Designs and validates shared data architecture.', true, true),
  ('worker', 'Worker', 'Executes assigned tasks under a lease and writes attributed results.', true, true),
  ('observer', 'Observer', 'Read-only access to approved shared project context.', true, true)
ON CONFLICT (role_key) DO NOTHING;

INSERT INTO private.agent_role_capabilities (role_key, capability)
VALUES
  ('coordinator', 'memory.read'),
  ('coordinator', 'memory.event.append'),
  ('coordinator', 'memory.checkpoint.write'),
  ('coordinator', 'task.claim'),
  ('coordinator', 'task.lease.renew'),
  ('coordinator', 'task.status.update'),
  ('coordinator', 'task.approval.request'),
  ('coordinator', 'repository.branch.create'),
  ('coordinator', 'repository.pull_request.open'),

  ('security_auditor', 'memory.read'),
  ('security_auditor', 'memory.event.append'),
  ('security_auditor', 'memory.checkpoint.write'),
  ('security_auditor', 'task.claim'),
  ('security_auditor', 'task.lease.renew'),
  ('security_auditor', 'identity.audit.read'),

  ('data_architect', 'memory.read'),
  ('data_architect', 'memory.event.append'),
  ('data_architect', 'memory.checkpoint.write'),
  ('data_architect', 'task.claim'),
  ('data_architect', 'task.lease.renew'),
  ('data_architect', 'task.status.update'),
  ('data_architect', 'repository.branch.create'),
  ('data_architect', 'repository.pull_request.open'),

  ('worker', 'memory.read'),
  ('worker', 'memory.event.append'),
  ('worker', 'memory.checkpoint.write'),
  ('worker', 'task.claim'),
  ('worker', 'task.lease.renew'),

  ('observer', 'memory.read')
ON CONFLICT (role_key, capability) DO NOTHING;

ALTER TABLE private.agent_roles ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_role_capabilities ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_principals ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_connections ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_task_leases ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_write_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_activity_log ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.agent_roles,
  private.agent_role_capabilities,
  private.agent_principals,
  private.agent_connections,
  private.agent_task_leases,
  private.agent_write_requests,
  private.agent_activity_log
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.agent_roles,
  private.agent_role_capabilities,
  private.agent_principals,
  private.agent_connections,
  private.agent_task_leases,
  private.agent_write_requests
TO service_role;

-- Activity is append-only even for service_role application code.
GRANT SELECT, INSERT ON TABLE private.agent_activity_log TO service_role;

COMMENT ON SCHEMA private IS
  'Internal SCRAPERCREATOR registry and continuity data; not exposed through the Supabase Data API.';
COMMENT ON TABLE private.agent_roles IS
  'Configurable logical role presets; permissions are explicit capability rows.';
COMMENT ON TABLE private.agent_role_capabilities IS
  'Allowlisted capabilities per logical agent role; absence means deny.';
COMMENT ON TABLE private.agent_principals IS
  'Logical agent identities and role assignments. A principal is not an authentication credential.';
COMMENT ON TABLE private.agent_connections IS
  'Individually revocable authenticated runtimes. claimed_account_label is unverified user-supplied metadata; provider fields are trusted only when populated by a verified provider flow.';
COMMENT ON TABLE private.agent_task_leases IS
  'One current lease slot per project/task. lease_generation is a fencing token and must increase when an expired lease is reclaimed.';
COMMENT ON TABLE private.agent_write_requests IS
  'Per-connection idempotency ledger. A request ID reused with a different payload hash must be rejected.';
COMMENT ON TABLE private.agent_activity_log IS
  'Append-only actor attribution ledger; application roles receive no UPDATE or DELETE privileges.';
