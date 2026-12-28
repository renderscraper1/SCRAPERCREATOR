-- Separate, authenticated-by-HMAC machine identity for the SCRAPERCREATOR AI shadow supervisor.
-- Sandbox-first. This gateway exposes only:
--   1) list_submitted: read task metadata for manifest-backed submitted reports.
--   2) read_report: reconstruct and SHA-256 verify a submitted report.
--   3) record_shadow: append an immutable AI recommendation; NEVER changes task state.
-- It does not call agent_review_submitted_task and has no accept/return capability.

ALTER TABLE private.agent_connections
  ALTER COLUMN auth_user_id DROP NOT NULL;

ALTER TABLE private.agent_connections
  ADD CONSTRAINT agent_connections_api_agent_auth_optional_check
  CHECK (auth_user_id IS NOT NULL OR transport_kind = 'api_agent');

INSERT INTO private.agent_roles
  (role_key, display_name, description, enabled, is_system_role)
VALUES
  ('supervisor_service', 'Supervisor service',
   'Non-human, HMAC-authenticated shadow evaluator. Read submitted audit reports and append shadow recommendations only.',
   true, false);

INSERT INTO private.agent_role_capabilities (role_key, capability)
VALUES
  ('supervisor_service', 'memory.read'),
  ('supervisor_service', 'task.review.read');

CREATE TABLE private.agent_supervisor_machine_credentials (
  connection_id uuid PRIMARY KEY
    REFERENCES private.agent_connections(connection_id) ON DELETE RESTRICT,
  secret_id uuid NOT NULL,
  enabled boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  rotated_at timestamptz,
  revoked_at timestamptz,
  CONSTRAINT agent_supervisor_machine_credential_revocation_check
    CHECK ((enabled AND revoked_at IS NULL) OR (NOT enabled))
);

CREATE TABLE private.agent_supervisor_nonces (
  connection_id uuid NOT NULL
    REFERENCES private.agent_connections(connection_id) ON DELETE RESTRICT,
  nonce uuid NOT NULL,
  request_id uuid NOT NULL,
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (connection_id, nonce)
);

CREATE INDEX agent_supervisor_nonces_expiry_idx
  ON private.agent_supervisor_nonces (expires_at);

CREATE TABLE private.agent_supervisor_shadow_decisions (
  decision_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  task_id text NOT NULL,
  report_batch_id uuid NOT NULL,
  model_id text NOT NULL,
  evaluator_version text NOT NULL,
  report_sha256 text NOT NULL CHECK (report_sha256 ~ '^[0-9a-f]{64}$'),
  request_id uuid NOT NULL UNIQUE,
  request_payload_sha256 text NOT NULL CHECK (request_payload_sha256 ~ '^[0-9a-f]{64}$'),
  decision text NOT NULL CHECK (decision IN ('accept', 'return_for_revision', 'escalate')),
  confidence numeric CHECK (confidence IS NULL OR (confidence >= 0 AND confidence <= 1)),
  risk_level text CHECK (risk_level IS NULL OR risk_level IN ('low', 'moderate', 'high', 'critical')),
  rationale text NOT NULL DEFAULT '',
  evaluation jsonb NOT NULL CHECK (jsonb_typeof(evaluation) = 'object'),
  principal_id uuid NOT NULL REFERENCES private.agent_principals(principal_id) ON DELETE RESTRICT,
  connection_id uuid NOT NULL REFERENCES private.agent_connections(connection_id) ON DELETE RESTRICT,
  event_id uuid NOT NULL REFERENCES private.agent_continuity_events(event_id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT agent_supervisor_shadow_decision_evaluator_once
    UNIQUE (task_id, report_batch_id, model_id, evaluator_version)
);

ALTER TABLE private.agent_supervisor_machine_credentials ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_supervisor_nonces ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_supervisor_shadow_decisions ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON private.agent_supervisor_machine_credentials FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON private.agent_supervisor_nonces FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON private.agent_supervisor_shadow_decisions FROM PUBLIC, anon, authenticated, service_role;

GRANT SELECT, INSERT, UPDATE ON private.agent_supervisor_machine_credentials TO agent_gateway_owner;
GRANT SELECT, INSERT, DELETE ON private.agent_supervisor_nonces TO agent_gateway_owner;
GRANT SELECT, INSERT ON private.agent_supervisor_shadow_decisions TO agent_gateway_owner;

CREATE POLICY agent_supervisor_machine_credentials_gateway
  ON private.agent_supervisor_machine_credentials
  FOR ALL TO agent_gateway_owner USING (true) WITH CHECK (true);
CREATE POLICY agent_supervisor_nonces_gateway
  ON private.agent_supervisor_nonces
  FOR ALL TO agent_gateway_owner USING (true) WITH CHECK (true);
CREATE POLICY agent_supervisor_shadow_decisions_gateway
  ON private.agent_supervisor_shadow_decisions
  FOR ALL TO agent_gateway_owner USING (true) WITH CHECK (true);

GRANT USAGE ON SCHEMA extensions TO agent_gateway_owner;
-- The gateway owner already owns agent_reconstruct_report_batch and already has
-- EXECUTE on record_agent_continuity_event; preserve those existing ACLs unchanged.

DO $provision$
DECLARE
  v_principal_id uuid;
  v_connection_id uuid;
  v_secret_id uuid;
BEGIN
  IF EXISTS (
    SELECT 1 FROM private.agent_principals
    WHERE agent_key = 'scrapercreator_supervisor_service'
  ) THEN
    RAISE EXCEPTION 'supervisor service principal already exists; inspect and reconcile before rerunning';
  END IF;

  INSERT INTO private.agent_principals (agent_key, display_name, role_key, description)
  VALUES (
    'scrapercreator_supervisor_service',
    'SCRAPERCREATOR Shadow Supervisor',
    'supervisor_service',
    'Separate HMAC-authenticated Cloudflare Worker identity. Shadow-only; cannot accept or return tasks.'
  )
  RETURNING principal_id INTO v_principal_id;

  INSERT INTO private.agent_connections (
    principal_id, auth_user_id, transport_kind, claimed_account_label
  )
  VALUES (
    v_principal_id, NULL, 'api_agent', 'Cloudflare AI Shadow Supervisor'
  )
  RETURNING connection_id INTO v_connection_id;

  v_secret_id := vault.create_secret(
    encode(extensions.gen_random_bytes(32), 'hex'),
    'scrapercreator-supervisor-shadow-hmac',
    'HMAC signing secret for the sandbox Cloudflare AI shadow supervisor; rotate by replacing this Vault secret and Worker secret together.',
    NULL
  );

  INSERT INTO private.agent_supervisor_machine_credentials (connection_id, secret_id)
  VALUES (v_connection_id, v_secret_id);
END;
$provision$;

-- The gateway is deliberately exposed only through the anon Data API role, with HMAC
-- authentication performed before any query or write. No arbitrary SQL or Auth bypass.
-- Keep Vault decryption privileges inside a narrow helper owned by postgres.
-- agent_gateway_owner can call this no-argument helper, but cannot query Vault itself
-- or select arbitrary secret IDs.
CREATE OR REPLACE FUNCTION private.agent_supervisor_get_hmac_secret()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private', 'vault'
AS $vault_secret$
  SELECT ds.decrypted_secret
  FROM private.agent_supervisor_machine_credentials AS cred
  JOIN private.agent_connections AS c
    ON c.connection_id = cred.connection_id
  JOIN private.agent_principals AS p
    ON p.principal_id = c.principal_id
  JOIN vault.decrypted_secrets AS ds
    ON ds.id = cred.secret_id
  WHERE cred.enabled = true
    AND cred.revoked_at IS NULL
    AND c.transport_kind = 'api_agent'
    AND c.auth_user_id IS NULL
    AND c.status = 'active'
    AND p.agent_key = 'scrapercreator_supervisor_service'
    AND p.status = 'active'
    AND p.role_key = 'supervisor_service'
  LIMIT 1;
$vault_secret$;

REVOKE ALL ON FUNCTION private.agent_supervisor_get_hmac_secret()
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION private.agent_supervisor_get_hmac_secret()
  TO agent_gateway_owner;

GRANT CREATE ON SCHEMA public TO agent_gateway_owner;
SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION public.agent_supervisor_shadow_gateway(
  p_payload_text text,
  p_signature text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private', 'extensions'
AS $function$
DECLARE
  v_payload jsonb;
  v_action text;
  v_now_ms bigint;
  v_nonce uuid;
  v_request_id uuid;
  v_task_id text;
  v_batch_id uuid;
  v_model_id text;
  v_evaluator_version text;
  v_report_sha256 text;
  v_report jsonb;
  v_result jsonb;
  v_evaluation jsonb;
  v_decision text;
  v_confidence numeric;
  v_risk_level text;
  v_rationale text;
  v_payload_hash text;
  v_secret text;
  v_expected_signature text;
  v_principal_id uuid;
  v_connection_id uuid;
  v_limit integer;
  v_tasks jsonb;
  v_existing private.agent_supervisor_shadow_decisions%ROWTYPE;
  v_event_id uuid;
  v_decision_id uuid;
  v_status text;
BEGIN
  IF p_payload_text IS NULL
     OR octet_length(p_payload_text) < 2
     OR octet_length(p_payload_text) > 65536
     OR p_signature IS NULL
     OR p_signature !~ '^[0-9a-fA-F]{64}$' THEN
    RAISE EXCEPTION 'invalid supervisor request'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_payload := p_payload_text::jsonb;
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'invalid supervisor request'
      USING ERRCODE = '22023';
  END;

  IF jsonb_typeof(v_payload) IS DISTINCT FROM 'object'
     OR v_payload->>'timestamp_ms' !~ '^[0-9]{13}$'
     OR v_payload->>'nonce' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     OR v_payload->>'request_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     OR v_payload->>'action' IS NULL
     OR v_payload->>'action' NOT IN ('list_submitted', 'read_report', 'record_shadow') THEN
    RAISE EXCEPTION 'invalid supervisor request'
      USING ERRCODE = '22023';
  END IF;

  v_now_ms := floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint;
  IF abs(v_now_ms - (v_payload->>'timestamp_ms')::bigint) > 300000 THEN
    RAISE EXCEPTION 'supervisor request expired'
      USING ERRCODE = '42501';
  END IF;

  v_nonce := (v_payload->>'nonce')::uuid;
  v_request_id := (v_payload->>'request_id')::uuid;
  v_action := v_payload->>'action';

  SELECT p.principal_id, c.connection_id
    INTO v_principal_id, v_connection_id
  FROM private.agent_supervisor_machine_credentials AS cred
  JOIN private.agent_connections AS c
    ON c.connection_id = cred.connection_id
  JOIN private.agent_principals AS p
    ON p.principal_id = c.principal_id
  WHERE cred.enabled = true
    AND cred.revoked_at IS NULL
    AND c.transport_kind = 'api_agent'
    AND c.auth_user_id IS NULL
    AND c.status = 'active'
    AND p.agent_key = 'scrapercreator_supervisor_service'
    AND p.status = 'active'
    AND p.role_key = 'supervisor_service'
  LIMIT 1;

  v_secret := private.agent_supervisor_get_hmac_secret();

  IF v_connection_id IS NULL OR v_secret IS NULL THEN
    RAISE EXCEPTION 'supervisor identity is disabled'
      USING ERRCODE = '42501';
  END IF;

  v_expected_signature := encode(
    extensions.hmac(
      convert_to(p_payload_text, 'UTF8'),
      convert_to(v_secret, 'UTF8'),
      'sha256'
    ),
    'hex'
  );
  IF lower(p_signature) <> v_expected_signature THEN
    RAISE EXCEPTION 'supervisor authentication failed'
      USING ERRCODE = '42501';
  END IF;

  DELETE FROM private.agent_supervisor_nonces
  WHERE expires_at < clock_timestamp() - interval '1 day';

  INSERT INTO private.agent_supervisor_nonces (
    connection_id, nonce, request_id, expires_at
  )
  VALUES (
    v_connection_id, v_nonce, v_request_id, clock_timestamp() + interval '1 day'
  );


  IF v_action = 'list_submitted' THEN
    v_limit := COALESCE((v_payload->>'limit')::integer, 1);
    IF v_limit < 1 OR v_limit > 5 THEN
      RAISE EXCEPTION 'limit must be between 1 and 5'
        USING ERRCODE = '22023';
    END IF;

    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'task_id', t.task_id,
          'title', t.title,
          'objective', t.objective,
          'acceptance_gate', t.acceptance_gate,
          'priority', t.priority,
          'submitted_at', t.submitted_at,
          'report_batch_id', t.batch_id,
          'report_sha256', t.total_sha256,
          'report_chars', t.total_chars,
          'report_bytes', t.total_bytes
        )
        ORDER BY t.priority ASC, t.submitted_at ASC
      ),
      '[]'::jsonb
    )
    INTO v_tasks
    FROM (
      SELECT t.*, b.batch_id, b.total_sha256, b.total_chars,
             b.total_bytes, b.submitted_at
      FROM private.agent_continuity_tasks AS t
      JOIN LATERAL (
        SELECT rb.batch_id, rb.total_sha256, rb.total_chars,
               rb.total_bytes, rb.submitted_at
        FROM private.agent_report_batches AS rb
        WHERE rb.project_key = 'scrapercreator'
          AND rb.task_id = t.task_id
          AND rb.status = 'submitted'
          AND rb.total_sha256 IS NOT NULL
        ORDER BY rb.submitted_at DESC NULLS LAST, rb.created_at DESC
        LIMIT 1
      ) AS b ON true
      WHERE t.project_key = 'scrapercreator'
        AND t.status = 'submitted'
        AND NOT EXISTS (
          SELECT 1
          FROM private.agent_supervisor_shadow_decisions AS prior
          WHERE prior.task_id = t.task_id
            AND prior.report_batch_id = b.batch_id
            AND prior.model_id = '@cf/cloudflare/clef'
            AND prior.evaluator_version = 'clef-audit-gate-v1.0.0'
        )
      ORDER BY t.priority ASC, t.updated_at DESC
      LIMIT v_limit
    ) AS t;

    INSERT INTO private.agent_activity_log (
      principal_id, connection_id, transport_kind, action, project_key,
      task_id, request_id, outcome, details, source_refs
    )
    VALUES (
      v_principal_id, v_connection_id, 'api_agent',
      'agent_supervisor_shadow_list', 'scrapercreator',
      NULL, v_request_id, 'success',
      jsonb_build_object('returned_count', jsonb_array_length(v_tasks), 'shadow_only', true),
      '{}'::jsonb
    );

    RETURN jsonb_build_object(
      'ok', true, 'action', v_action, 'count', jsonb_array_length(v_tasks),
      'tasks', v_tasks
    );
  END IF;

  v_task_id := v_payload->>'task_id';
  IF nullif(btrim(v_task_id), '') IS NULL THEN
    RAISE EXCEPTION 'task_id is required'
      USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_batch_id := (v_payload->>'report_batch_id')::uuid;
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'report_batch_id is required'
      USING ERRCODE = '22023';
  END;

  v_report := private.agent_reconstruct_report_batch(v_task_id, v_batch_id);

  IF v_action = 'read_report' THEN
    INSERT INTO private.agent_activity_log (
      principal_id, connection_id, transport_kind, action, project_key,
      task_id, request_id, outcome, details, source_refs
    )
    VALUES (
      v_principal_id, v_connection_id, 'api_agent',
      'agent_supervisor_shadow_read', 'scrapercreator',
      v_task_id, v_request_id, 'success',
      jsonb_build_object(
        'report_batch_id', v_batch_id,
        'report_sha256', v_report->>'sha256',
        'integrity_level', v_report->>'integrity_level',
        'shadow_only', true
      ),
      jsonb_build_object('report_batch_id', v_batch_id)
    );

    RETURN jsonb_build_object(
      'ok', true,
      'action', v_action,
      'task_id', v_task_id,
      'report_batch_id', v_batch_id,
      'report', v_report
    );
  END IF;

  IF v_action <> 'record_shadow' THEN
    RAISE EXCEPTION 'unsupported supervisor action'
      USING ERRCODE = '22023';
  END IF;

  v_report_sha256 := lower(v_payload->>'report_sha256');
  IF v_report->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report->>'sha256' IS DISTINCT FROM v_report_sha256
     OR v_payload->>'model_id' IS DISTINCT FROM '@cf/cloudflare/clef'
     OR nullif(btrim(v_payload->>'evaluator_version'), '') IS NULL
     OR jsonb_typeof(v_payload->'evaluation') IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'shadow evaluation does not match a verified manifest-backed report'
      USING ERRCODE = '22023';
  END IF;

  v_evaluation := v_payload->'evaluation';
  v_decision := v_evaluation->>'decision';
  v_rationale := COALESCE(v_evaluation->>'rationale', '');
  v_risk_level := v_evaluation->>'risk_level';

  IF v_decision IS NULL
     OR v_decision NOT IN ('accept', 'return_for_revision', 'escalate')
     OR length(v_rationale) > 2000
     OR (v_risk_level IS NOT NULL AND v_risk_level NOT IN ('low', 'moderate', 'high', 'critical')) THEN
    RAISE EXCEPTION 'invalid shadow evaluation result'
      USING ERRCODE = '22023';
  END IF;

  IF COALESCE(v_evaluation->>'confidence', '') ~ '^(0(\.[0-9]+)?|1(\.0+)?)$' THEN
    v_confidence := (v_evaluation->>'confidence')::numeric;
  ELSE
    v_confidence := NULL;
  END IF;

  v_model_id := v_payload->>'model_id';
  v_evaluator_version := v_payload->>'evaluator_version';
  v_payload_hash := encode(
    extensions.digest(
      convert_to(
        jsonb_build_object(
          'task_id', v_task_id,
          'report_batch_id', v_batch_id,
          'report_sha256', v_report_sha256,
          'model_id', v_model_id,
          'evaluator_version', v_evaluator_version,
          'evaluation', v_evaluation
        )::text,
        'UTF8'
      ),
      'sha256'
    ),
    'hex'
  );

  SELECT *
    INTO v_existing
  FROM private.agent_supervisor_shadow_decisions
  WHERE request_id = v_request_id;

  IF FOUND THEN
    IF v_existing.request_payload_sha256 IS DISTINCT FROM v_payload_hash THEN
      RAISE EXCEPTION 'request_id replay payload mismatch'
        USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object(
      'ok', true, 'shadow_only', true, 'replayed', true,
      'decision_id', v_existing.decision_id, 'event_id', v_existing.event_id
    );
  END IF;

  SELECT *
    INTO v_existing
  FROM private.agent_supervisor_shadow_decisions
  WHERE task_id = v_task_id
    AND report_batch_id = v_batch_id
    AND model_id = v_model_id
    AND evaluator_version = v_evaluator_version;

  IF FOUND THEN
    IF v_existing.request_payload_sha256 IS DISTINCT FROM v_payload_hash THEN
      RAISE EXCEPTION 'a different shadow evaluation already exists for this task/model/version'
        USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object(
      'ok', true, 'shadow_only', true, 'replayed', true,
      'decision_id', v_existing.decision_id, 'event_id', v_existing.event_id
    );
  END IF;

  SELECT t.status
    INTO v_status
  FROM private.agent_continuity_tasks AS t
  WHERE t.project_key = 'scrapercreator'
    AND t.task_id = v_task_id;

  IF v_status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'task is no longer submitted; shadow decision not stored'
      USING ERRCODE = '55000';
  END IF;

  v_event_id := private.record_agent_continuity_event(
    'scrapercreator',
    'test_result',
    '[SHADOW ONLY] AI supervisor recommendation — no task transition',
    jsonb_build_object(
      'mode', 'shadow_only',
      'task_id', v_task_id,
      'report_batch_id', v_batch_id,
      'report_sha256', v_report_sha256,
      'model_id', v_model_id,
      'evaluator_version', v_evaluator_version,
      'decision', v_decision,
      'confidence', v_confidence,
      'risk_level', v_risk_level,
      'rationale', v_rationale,
      'evaluation', v_evaluation,
      'request_id', v_request_id,
      'task_status_changed', false
    ),
    v_task_id,
    'normal',
    jsonb_build_object(
      'report_batch_id', v_batch_id,
      'report_sha256', v_report_sha256,
      'model_id', v_model_id,
      'request_id', v_request_id
    ),
    ARRAY['supervisor_shadow', 'ai_evaluation', 'no_status_change']::text[]
  );

  INSERT INTO private.agent_supervisor_shadow_decisions (
    task_id, report_batch_id, model_id, evaluator_version, report_sha256,
    request_id, request_payload_sha256, decision, confidence, risk_level,
    rationale, evaluation, principal_id, connection_id, event_id
  )
  VALUES (
    v_task_id, v_batch_id, v_model_id, v_evaluator_version, v_report_sha256,
    v_request_id, v_payload_hash, v_decision, v_confidence, v_risk_level,
    v_rationale, v_evaluation, v_principal_id, v_connection_id, v_event_id
  )
  RETURNING decision_id INTO v_decision_id;

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key,
    task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    v_principal_id, v_connection_id, 'api_agent',
    'agent_supervisor_shadow_decision', 'scrapercreator',
    v_task_id, v_request_id, 'success',
    jsonb_build_object(
      'decision_id', v_decision_id,
      'event_id', v_event_id,
      'decision', v_decision,
      'shadow_only', true,
      'task_status_changed', false
    ),
    jsonb_build_object(
      'report_batch_id', v_batch_id,
      'report_sha256', v_report_sha256,
      'model_id', v_model_id
    )
  );

  RETURN jsonb_build_object(
    'ok', true, 'shadow_only', true, 'replayed', false,
    'decision_id', v_decision_id, 'event_id', v_event_id,
    'task_id', v_task_id, 'task_status_changed', false
  );
END;
$function$;
RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM agent_gateway_owner;

-- The function owner must perform the PUBLIC revoke so the implicit execute
-- grant is removed from the function ACL itself.
SET ROLE agent_gateway_owner;
REVOKE ALL ON FUNCTION public.agent_supervisor_shadow_gateway(text, text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_supervisor_shadow_gateway(text, text)
  TO anon;
RESET ROLE;
