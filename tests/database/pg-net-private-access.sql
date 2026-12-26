-- pg_net queue and response access boundary regression.
-- The caller is a trusted migration test role in an isolated database.

DO $pg_net_private_access$
BEGIN
  IF has_schema_privilege('anon', 'net', 'USAGE')
     OR has_schema_privilege('authenticated', 'net', 'USAGE') THEN
    RAISE EXCEPTION 'Untrusted API roles must not have USAGE on the net schema';
  END IF;

  IF has_table_privilege('anon', 'net.http_request_queue', 'SELECT')
     OR has_table_privilege('authenticated', 'net.http_request_queue', 'SELECT')
     OR has_table_privilege('service_role', 'net.http_request_queue', 'SELECT') THEN
    RAISE EXCEPTION 'Persisted pg_net request headers must not be readable by client or service roles';
  END IF;

  IF has_table_privilege('anon', 'net._http_response', 'SELECT')
     OR has_table_privilege('authenticated', 'net._http_response', 'SELECT') THEN
    RAISE EXCEPTION 'pg_net response content must not be readable by anon/authenticated';
  END IF;

  IF NOT has_table_privilege('service_role', 'net.http_request_queue', 'INSERT')
     OR NOT has_table_privilege('service_role', 'net._http_response', 'SELECT') THEN
    RAISE EXCEPTION 'service_role must retain only the pg_net enqueue and response-read access it needs';
  END IF;

  IF NOT has_sequence_privilege('service_role', 'net.http_request_queue_id_seq', 'USAGE') THEN
    RAISE EXCEPTION 'service_role must retain sequence USAGE for pg_net enqueue';
  END IF;

  IF NOT has_schema_privilege('service_role', 'net', 'USAGE')
     OR NOT has_function_privilege('service_role', 'net.http_post(text,jsonb,jsonb,jsonb,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service_role must retain trusted backend pg_net invocation access';
  END IF;

  IF NOT has_table_privilege('postgres', 'net.http_request_queue', 'INSERT')
     OR NOT has_function_privilege('postgres', 'net.http_post(text,jsonb,jsonb,jsonb,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'postgres must retain the existing pg_cron worker access';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_class relation, aclexplode(relation.relacl) privilege
    WHERE relation.oid = 'net.http_request_queue'::regclass
      AND privilege.grantee = 'postgres'::regrole
      AND privilege.privilege_type = 'INSERT'
  ) OR NOT EXISTS (
    SELECT 1
    FROM pg_class relation, aclexplode(relation.relacl) privilege
    WHERE relation.oid = 'net._http_response'::regclass
      AND privilege.grantee = 'postgres'::regrole
      AND privilege.privilege_type = 'SELECT'
  ) OR NOT EXISTS (
    SELECT 1
    FROM pg_class relation, aclexplode(relation.relacl) privilege
    WHERE relation.oid = 'net.http_request_queue_id_seq'::regclass
      AND privilege.grantee = 'postgres'::regrole
      AND privilege.privilege_type = 'USAGE'
  ) THEN
    RAISE EXCEPTION 'postgres cron-worker privileges must be explicit, not inherited from PUBLIC';
  END IF;
END;
$pg_net_private_access$;
