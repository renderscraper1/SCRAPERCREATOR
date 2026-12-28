-- HMAC-only supervisor gateway contract test.
-- Creates one disposable manifest-backed submitted task, checks list/read/record,
-- invalid signature and nonce replay, then rolls back every fixture and audit row.
BEGIN;

DO $preflight$
BEGIN
  IF EXISTS (
    SELECT 1 FROM private.agent_continuity_tasks
    WHERE project_key='scrapercreator' AND task_id='SUPERVISOR-SHADOW-QA-001'
  ) OR EXISTS (
    SELECT 1 FROM private.agent_report_batches
    WHERE batch_id='d2000000-0000-4000-8000-000000000001'
  ) OR EXISTS (
    SELECT 1 FROM private.agent_continuity_events
    WHERE event_id='d1000000-0000-4000-8000-000000000001'
  ) THEN
    RAISE EXCEPTION 'supervisor shadow QA fixture collision';
  END IF;
END;
$preflight$;

INSERT INTO private.agent_continuity_state (project_key)
VALUES ('scrapercreator')
ON CONFLICT (project_key) DO NOTHING;

INSERT INTO private.agent_continuity_tasks (
  project_key, task_id, title, status, priority, objective, acceptance_gate,
  next_action, dependencies, source_refs, metadata, assigned_agent_key
)
VALUES (
  'scrapercreator',
  'SUPERVISOR-SHADOW-QA-001',
  'Supervisor HMAC QA fixture',
  'submitted',
  1,
  'Verify the isolated HMAC-only shadow-review gateway.',
  'The gateway must list and read a manifest-backed report, write a shadow decision, reject invalid signatures and replayed nonces, and never change task status.',
  'Rollback-only database contract test.',
  ARRAY[]::text[],
  '{}'::jsonb,
  '{}'::jsonb,
  'operador_a'
);

INSERT INTO private.agent_continuity_events (
  event_id, project_key, task_id, event_type, importance, summary,
  details, source_refs, tags, created_at
)
VALUES (
  'd1000000-0000-4000-8000-000000000001',
  'scrapercreator',
  'SUPERVISOR-SHADOW-QA-001',
  'progress',
  'normal',
  'Supervisor HMAC QA report part 1',
  jsonb_build_object(
    'report',
    '## Architecture' || E'\n' ||
    'The gateway uses a distinct api_agent principal and a Vault-backed HMAC secret.' || E'\n' ||
    '## Evidence' || E'\n' ||
    'This report fixture verifies the manifest-backed reconstruction path.' || E'\n' ||
    '## Limits' || E'\n' ||
    'This test is read-only with respect to task state and ends in ROLLBACK.',
    'report_batch_id','d2000000-0000-4000-8000-000000000001',
    'report_part','1',
    'report_parts_total','1',
    'report_sha256',encode(extensions.digest(convert_to(
      '## Architecture' || E'\n' ||
      'The gateway uses a distinct api_agent principal and a Vault-backed HMAC secret.' || E'\n' ||
      '## Evidence' || E'\n' ||
      'This report fixture verifies the manifest-backed reconstruction path.' || E'\n' ||
      '## Limits' || E'\n' ||
      'This test is read-only with respect to task state and ends in ROLLBACK.',
      'UTF8'), 'sha256'),'hex')
  ),
  '{}'::jsonb,
  ARRAY['free_bridge','report_chunk']::text[],
  clock_timestamp()
);

INSERT INTO private.agent_report_batches (
  batch_id, project_key, task_id, principal_id, connection_id, lease_generation,
  expected_parts, summary, next_action, target_status, status, part_count,
  total_bytes, total_chars, total_sha256, created_at, updated_at,
  completed_at, submitted_at
)
SELECT
  'd2000000-0000-4000-8000-000000000001',
  'scrapercreator',
  'SUPERVISOR-SHADOW-QA-001',
  p.principal_id,
  c.connection_id,
  1,
  1,
  'HMAC shadow fixture',
  'Verify the gateway',
  'submitted',
  'submitted',
  1,
  octet_length(e.details->>'report'),
  char_length(e.details->>'report'),
  encode(extensions.digest(convert_to(e.details->>'report','UTF8'),'sha256'),'hex'),
  clock_timestamp(),
  clock_timestamp(),
  clock_timestamp(),
  clock_timestamp()
FROM private.agent_principals p
JOIN private.agent_connections c
  ON c.principal_id=p.principal_id
 AND c.auth_user_id='3bb92422-4e6f-4141-81aa-664b737c7134'
JOIN private.agent_continuity_events e
  ON e.event_id='d1000000-0000-4000-8000-000000000001'
WHERE p.agent_key='operador_a';

INSERT INTO private.agent_report_batch_parts (
  batch_id, part_number, parts_total, event_id, part_bytes, part_sha256
)
SELECT
  'd2000000-0000-4000-8000-000000000001',
  1,
  1,
  e.event_id,
  octet_length(e.details->>'report'),
  encode(extensions.digest(convert_to(e.details->>'report','UTF8'),'sha256'),'hex')
FROM private.agent_continuity_events e
WHERE e.event_id='d1000000-0000-4000-8000-000000000001';

DO $contract$
DECLARE
  v_secret text;
  v_payload jsonb;
  v_payload_text text;
  v_signature text;
  v_response jsonb;
  v_list_payload_text text;
  v_list_signature text;
  v_report jsonb;
  v_evaluation jsonb;
  v_request_id uuid := 'd3000000-0000-4000-8000-000000000001';
  v_decision_id uuid;
  v_status text;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    RAISE EXCEPTION 'test requires no human Supabase Auth identity';
  END IF;

  IF NOT has_function_privilege('anon','public.agent_supervisor_shadow_gateway(text,text)','EXECUTE')
     OR has_function_privilege('authenticated','public.agent_supervisor_shadow_gateway(text,text)','EXECUTE')
     OR has_function_privilege('service_role','public.agent_supervisor_shadow_gateway(text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'gateway EXECUTE ACL is not anon-only';
  END IF;

  SELECT ds.decrypted_secret
    INTO v_secret
  FROM private.agent_supervisor_machine_credentials cred
  JOIN vault.decrypted_secrets ds ON ds.id=cred.secret_id
  JOIN private.agent_connections c ON c.connection_id=cred.connection_id
  JOIN private.agent_principals p ON p.principal_id=c.principal_id
  WHERE p.agent_key='scrapercreator_supervisor_service'
    AND c.transport_kind='api_agent'
    AND c.auth_user_id IS NULL
    AND cred.enabled=true
    AND cred.revoked_at IS NULL;

  IF v_secret IS NULL OR length(v_secret) < 32 THEN
    RAISE EXCEPTION 'Vault HMAC credential was not provisioned';
  END IF;

  v_payload := jsonb_build_object(
    'action','list_submitted',
    'timestamp_ms',floor(extract(epoch FROM clock_timestamp())*1000)::bigint,
    'nonce',gen_random_uuid(),
    'request_id',gen_random_uuid(),
    'limit',5
  );
  v_list_payload_text := v_payload::text;
  v_list_signature := encode(
    extensions.hmac(convert_to(v_list_payload_text,'UTF8'),convert_to(v_secret,'UTF8'),'sha256'),
    'hex'
  );
  v_response := public.agent_supervisor_shadow_gateway(v_list_payload_text,v_list_signature);
  IF v_response->>'ok' IS DISTINCT FROM 'true'
     OR NOT (v_response->'tasks' @> '[{"task_id":"SUPERVISOR-SHADOW-QA-001"}]'::jsonb) THEN
    RAISE EXCEPTION 'list_submitted did not return the manifest-backed QA task: %',v_response;
  END IF;

  -- Replaying the same signed nonce must be rejected, even when the signature is valid.
  BEGIN
    PERFORM public.agent_supervisor_shadow_gateway(v_list_payload_text,v_list_signature);
    RAISE EXCEPTION 'replayed nonce was accepted';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;

  -- An invalid HMAC must fail closed.
  BEGIN
    PERFORM public.agent_supervisor_shadow_gateway(v_list_payload_text,repeat('0',64));
    RAISE EXCEPTION 'invalid HMAC signature was accepted';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  v_payload := jsonb_build_object(
    'action','read_report',
    'timestamp_ms',floor(extract(epoch FROM clock_timestamp())*1000)::bigint,
    'nonce',gen_random_uuid(),
    'request_id',gen_random_uuid(),
    'task_id','SUPERVISOR-SHADOW-QA-001',
    'report_batch_id','d2000000-0000-4000-8000-000000000001'
  );
  v_payload_text := v_payload::text;
  v_signature := encode(
    extensions.hmac(convert_to(v_payload_text,'UTF8'),convert_to(v_secret,'UTF8'),'sha256'),
    'hex'
  );
  v_response := public.agent_supervisor_shadow_gateway(v_payload_text,v_signature);
  v_report := v_response->'report';
  IF v_response->>'ok' IS DISTINCT FROM 'true'
     OR v_report->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_report->>'part_count' IS DISTINCT FROM '1'
     OR v_report->>'sha256' !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'read_report integrity verification failed: %',v_response;
  END IF;

  v_evaluation := jsonb_build_object(
    'decision','accept',
    'confidence',0.77,
    'risk_level','low',
    'rationale','Contract test only; no task transition.',
    'shadow_only',true
  );
  v_payload := jsonb_build_object(
    'action','record_shadow',
    'timestamp_ms',floor(extract(epoch FROM clock_timestamp())*1000)::bigint,
    'nonce',gen_random_uuid(),
    'request_id',v_request_id,
    'task_id','SUPERVISOR-SHADOW-QA-001',
    'report_batch_id','d2000000-0000-4000-8000-000000000001',
    'report_sha256',v_report->>'sha256',
    'model_id','@cf/cloudflare/clef',
    'evaluator_version','clef-audit-gate-v1.0.0',
    'evaluation',v_evaluation
  );
  v_payload_text := v_payload::text;
  v_signature := encode(
    extensions.hmac(convert_to(v_payload_text,'UTF8'),convert_to(v_secret,'UTF8'),'sha256'),
    'hex'
  );
  v_response := public.agent_supervisor_shadow_gateway(v_payload_text,v_signature);

  IF v_response->>'ok' IS DISTINCT FROM 'true'
     OR v_response->>'shadow_only' IS DISTINCT FROM 'true'
     OR v_response->>'task_status_changed' IS DISTINCT FROM 'false'
     OR v_response->>'decision_id' IS NULL THEN
    RAISE EXCEPTION 'record_shadow did not store an immutable shadow result: %',v_response;
  END IF;
  v_decision_id := (v_response->>'decision_id')::uuid;

  SELECT status INTO v_status
  FROM private.agent_continuity_tasks
  WHERE project_key='scrapercreator' AND task_id='SUPERVISOR-SHADOW-QA-001';
  IF v_status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'shadow review changed task state: %',v_status;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM private.agent_supervisor_shadow_decisions
    WHERE decision_id=v_decision_id
      AND task_id='SUPERVISOR-SHADOW-QA-001'
      AND decision='accept'
  ) THEN
    RAISE EXCEPTION 'immutable shadow decision was not persisted';
  END IF;

  -- A retry with the same request_id and identical evaluation returns the prior result.
  v_payload := jsonb_build_object(
    'action','record_shadow',
    'timestamp_ms',floor(extract(epoch FROM clock_timestamp())*1000)::bigint,
    'nonce',gen_random_uuid(),
    'request_id',v_request_id,
    'task_id','SUPERVISOR-SHADOW-QA-001',
    'report_batch_id','d2000000-0000-4000-8000-000000000001',
    'report_sha256',v_report->>'sha256',
    'model_id','@cf/cloudflare/clef',
    'evaluator_version','clef-audit-gate-v1.0.0',
    'evaluation',v_evaluation
  );
  v_payload_text := v_payload::text;
  v_signature := encode(
    extensions.hmac(convert_to(v_payload_text,'UTF8'),convert_to(v_secret,'UTF8'),'sha256'),
    'hex'
  );
  v_response := public.agent_supervisor_shadow_gateway(v_payload_text,v_signature);
  IF v_response->>'replayed' IS DISTINCT FROM 'true'
     OR (v_response->>'decision_id')::uuid IS DISTINCT FROM v_decision_id THEN
    RAISE EXCEPTION 'record_shadow idempotent replay failed: %',v_response;
  END IF;
END;
$contract$;

ROLLBACK;
SELECT 'PASS: HMAC identity without human JWT, queue read, manifest SHA-256 read, invalid-signature denial, nonce replay denial, immutable shadow write, idempotency, and no task-state transition' AS result;
