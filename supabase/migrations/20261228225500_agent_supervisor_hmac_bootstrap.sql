-- One-time proof-of-possession bootstrap for the Cloudflare Worker HMAC key.
-- The Worker generates its key inside Cloudflare and only shares its SHA-256 commitment
-- with the deployment coordinator. On first scheduled execution, it submits the key over
-- HTTPS. This RPC accepts it only if it matches the pre-registered commitment, updates the
-- existing Vault secret, clears the commitment, and cannot be used to retrieve the secret.

ALTER TABLE private.agent_supervisor_machine_credentials
  ADD COLUMN secret_commitment text;

ALTER TABLE private.agent_supervisor_machine_credentials
  ADD COLUMN secret_fingerprint text;

ALTER TABLE private.agent_supervisor_machine_credentials
  ADD CONSTRAINT agent_supervisor_machine_secret_commitment_check
  CHECK (
    secret_commitment IS NULL
    OR secret_commitment ~ '^[0-9a-f]{64}$'
  );

ALTER TABLE private.agent_supervisor_machine_credentials
  ADD CONSTRAINT agent_supervisor_machine_secret_fingerprint_check
  CHECK (
    secret_fingerprint IS NULL
    OR secret_fingerprint ~ '^[0-9a-f]{64}$'
  );

CREATE OR REPLACE FUNCTION public.agent_supervisor_register_hmac_secret(
  p_secret text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private', 'vault', 'extensions'
AS $function$
DECLARE
  v_connection_id uuid;
  v_secret_id uuid;
  v_principal_id uuid;
  v_commitment text;
  v_actual_commitment text;
  v_request_id uuid := gen_random_uuid();
BEGIN
  IF p_secret IS NULL OR p_secret !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'invalid supervisor bootstrap proof'
      USING ERRCODE = '42501';
  END IF;

  SELECT
    cred.connection_id,
    cred.secret_id,
    p.principal_id,
    cred.secret_commitment
  INTO
    v_connection_id,
    v_secret_id,
    v_principal_id,
    v_commitment
  FROM private.agent_supervisor_machine_credentials AS cred
  JOIN private.agent_connections AS c
    ON c.connection_id = cred.connection_id
  JOIN private.agent_principals AS p
    ON p.principal_id = c.principal_id
  WHERE cred.enabled = true
    AND cred.revoked_at IS NULL
    AND c.connection_id = 'fdb195a3-bec7-4651-b260-d339b47d8ea7'
    AND c.transport_kind = 'api_agent'
    AND c.auth_user_id IS NULL
    AND c.status = 'active'
    AND p.agent_key = 'scrapercreator_supervisor_service'
    AND p.status = 'active'
    AND p.role_key = 'supervisor_service'
  FOR UPDATE OF cred;

  IF v_connection_id IS NULL THEN
    RAISE EXCEPTION 'supervisor bootstrap is disabled'
      USING ERRCODE = '42501';
  END IF;

  -- Once the commitment has been consumed, all further calls are harmless no-ops.
  IF v_commitment IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'registered', false, 'already_registered', true);
  END IF;

  v_actual_commitment := encode(
    extensions.digest(convert_to(p_secret, 'UTF8'), 'sha256'),
    'hex'
  );

  IF v_actual_commitment IS DISTINCT FROM v_commitment THEN
    RAISE EXCEPTION 'supervisor bootstrap proof did not match'
      USING ERRCODE = '42501';
  END IF;

  PERFORM vault.update_secret(
    v_secret_id,
    p_secret,
    'scrapercreator-supervisor-shadow-hmac-v2',
    'HMAC secret registered by the Cloudflare supervisor via one-time SHA-256 proof-of-possession.',
    NULL
  );

  UPDATE private.agent_supervisor_machine_credentials
  SET secret_commitment = NULL,
      secret_fingerprint = v_actual_commitment,
      rotated_at = clock_timestamp()
  WHERE connection_id = v_connection_id;

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key,
    task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    v_principal_id, v_connection_id, 'api_agent',
    'agent_supervisor_hmac_bootstrap', 'scrapercreator',
    NULL, v_request_id, 'success',
    jsonb_build_object(
      'secret_updated_in_vault', true,
      'commitment_consumed', true,
      'secret_value_logged', false
    ),
    '{}'::jsonb
  );

  RETURN jsonb_build_object('ok', true, 'registered', true);
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_supervisor_register_hmac_secret(text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_supervisor_register_hmac_secret(text)
  TO anon;

  );

ALTER TABLE private.agent_supervisor_machine_credentials
  ADD CONSTRAINT agent_supervisor_machine_secret_fingerprint_check
  CHECK (
    secret_fingerprint IS NULL
    OR secret_fingerprint ~ '^[0-9a-f]{64}

CREATE OR REPLACE FUNCTION public.agent_supervisor_register_hmac_secret(
  p_secret text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private', 'vault', 'extensions'
AS $function$
DECLARE
  v_connection_id uuid;
  v_secret_id uuid;
  v_principal_id uuid;
  v_commitment text;
  v_actual_commitment text;
  v_request_id uuid := gen_random_uuid();
BEGIN
  IF p_secret IS NULL OR p_secret !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'invalid supervisor bootstrap proof'
      USING ERRCODE = '42501';
  END IF;

  SELECT
    cred.connection_id,
    cred.secret_id,
    p.principal_id,
    cred.secret_commitment
  INTO
    v_connection_id,
    v_secret_id,
    v_principal_id,
    v_commitment
  FROM private.agent_supervisor_machine_credentials AS cred
  JOIN private.agent_connections AS c
    ON c.connection_id = cred.connection_id
  JOIN private.agent_principals AS p
    ON p.principal_id = c.principal_id
  WHERE cred.enabled = true
    AND cred.revoked_at IS NULL
    AND c.connection_id = 'fdb195a3-bec7-4651-b260-d339b47d8ea7'
    AND c.transport_kind = 'api_agent'
    AND c.auth_user_id IS NULL
    AND c.status = 'active'
    AND p.agent_key = 'scrapercreator_supervisor_service'
    AND p.status = 'active'
    AND p.role_key = 'supervisor_service'
  FOR UPDATE OF cred;

  IF v_connection_id IS NULL THEN
    RAISE EXCEPTION 'supervisor bootstrap is disabled'
      USING ERRCODE = '42501';
  END IF;

  -- Once the commitment has been consumed, all further calls are harmless no-ops.
  IF v_commitment IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'registered', false, 'already_registered', true);
  END IF;

  v_actual_commitment := encode(
    extensions.digest(convert_to(p_secret, 'UTF8'), 'sha256'),
    'hex'
  );

  IF v_actual_commitment IS DISTINCT FROM v_commitment THEN
    RAISE EXCEPTION 'supervisor bootstrap proof did not match'
      USING ERRCODE = '42501';
  END IF;

  PERFORM vault.update_secret(
    v_secret_id,
    p_secret,
    'scrapercreator-supervisor-shadow-hmac-v2',
    'HMAC secret registered by the Cloudflare supervisor via one-time SHA-256 proof-of-possession.',
    NULL
  );

  UPDATE private.agent_supervisor_machine_credentials
  SET secret_commitment = NULL,
      rotated_at = clock_timestamp()
  WHERE connection_id = v_connection_id;

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key,
    task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    v_principal_id, v_connection_id, 'api_agent',
    'agent_supervisor_hmac_bootstrap', 'scrapercreator',
    NULL, v_request_id, 'success',
    jsonb_build_object(
      'secret_updated_in_vault', true,
      'commitment_consumed', true,
      'secret_value_logged', false
    ),
    '{}'::jsonb
  );

  RETURN jsonb_build_object('ok', true, 'registered', true);
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_supervisor_register_hmac_secret(text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_supervisor_register_hmac_secret(text)
  TO anon;

  );

CREATE OR REPLACE FUNCTION public.agent_supervisor_register_hmac_secret(
  p_secret text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private', 'vault', 'extensions'
AS $function$
DECLARE
  v_connection_id uuid;
  v_secret_id uuid;
  v_principal_id uuid;
  v_commitment text;
  v_actual_commitment text;
  v_request_id uuid := gen_random_uuid();
BEGIN
  IF p_secret IS NULL OR p_secret !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'invalid supervisor bootstrap proof'
      USING ERRCODE = '42501';
  END IF;

  SELECT
    cred.connection_id,
    cred.secret_id,
    p.principal_id,
    cred.secret_commitment
  INTO
    v_connection_id,
    v_secret_id,
    v_principal_id,
    v_commitment
  FROM private.agent_supervisor_machine_credentials AS cred
  JOIN private.agent_connections AS c
    ON c.connection_id = cred.connection_id
  JOIN private.agent_principals AS p
    ON p.principal_id = c.principal_id
  WHERE cred.enabled = true
    AND cred.revoked_at IS NULL
    AND c.connection_id = 'fdb195a3-bec7-4651-b260-d339b47d8ea7'
    AND c.transport_kind = 'api_agent'
    AND c.auth_user_id IS NULL
    AND c.status = 'active'
    AND p.agent_key = 'scrapercreator_supervisor_service'
    AND p.status = 'active'
    AND p.role_key = 'supervisor_service'
  FOR UPDATE OF cred;

  IF v_connection_id IS NULL THEN
    RAISE EXCEPTION 'supervisor bootstrap is disabled'
      USING ERRCODE = '42501';
  END IF;

  -- Once the commitment has been consumed, all further calls are harmless no-ops.
  IF v_commitment IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'registered', false, 'already_registered', true);
  END IF;

  v_actual_commitment := encode(
    extensions.digest(convert_to(p_secret, 'UTF8'), 'sha256'),
    'hex'
  );

  IF v_actual_commitment IS DISTINCT FROM v_commitment THEN
    RAISE EXCEPTION 'supervisor bootstrap proof did not match'
      USING ERRCODE = '42501';
  END IF;

  PERFORM vault.update_secret(
    v_secret_id,
    p_secret,
    'scrapercreator-supervisor-shadow-hmac-v2',
    'HMAC secret registered by the Cloudflare supervisor via one-time SHA-256 proof-of-possession.',
    NULL
  );

  UPDATE private.agent_supervisor_machine_credentials
  SET secret_commitment = NULL,
      rotated_at = clock_timestamp()
  WHERE connection_id = v_connection_id;

  INSERT INTO private.agent_activity_log (
    principal_id, connection_id, transport_kind, action, project_key,
    task_id, request_id, outcome, details, source_refs
  )
  VALUES (
    v_principal_id, v_connection_id, 'api_agent',
    'agent_supervisor_hmac_bootstrap', 'scrapercreator',
    NULL, v_request_id, 'success',
    jsonb_build_object(
      'secret_updated_in_vault', true,
      'commitment_consumed', true,
      'secret_value_logged', false
    ),
    '{}'::jsonb
  );

  RETURN jsonb_build_object('ok', true, 'registered', true);
END;
$function$;

REVOKE ALL ON FUNCTION public.agent_supervisor_register_hmac_secret(text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_supervisor_register_hmac_secret(text)
  TO anon;
