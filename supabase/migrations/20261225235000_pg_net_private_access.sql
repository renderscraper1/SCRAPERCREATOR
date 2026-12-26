-- Restrict pg_net queue contents to trusted backend roles.
-- Request headers are persisted in net.http_request_queue; clients must not
-- be able to inspect queued headers or responses.

DO $secure_pg_net_access$
BEGIN
  IF to_regnamespace('net') IS NULL THEN
    RETURN;
  END IF;

  -- Remove client access to the pg_net namespace while preserving the
  -- explicit backend access already granted to service_role and postgres.
  EXECUTE 'REVOKE ALL ON SCHEMA net FROM PUBLIC, anon, authenticated';
  EXECUTE 'GRANT ALL ON SCHEMA net TO postgres';
  EXECUTE 'GRANT USAGE ON SCHEMA net TO service_role';

  -- pg_cron executes the existing extractor/discovery workers as postgres.
  -- postgres is not a superuser on Supabase, so grant its backend path
  -- explicitly instead of relying on privileges inherited from PUBLIC.
  EXECUTE 'GRANT ALL ON ALL TABLES IN SCHEMA net TO postgres';
  EXECUTE 'GRANT ALL ON ALL SEQUENCES IN SCHEMA net TO postgres';
  EXECUTE 'GRANT ALL ON ALL FUNCTIONS IN SCHEMA net TO postgres';

  -- service_role may enqueue work and read its response, but it cannot read
  -- queued request headers. The pg_net owner and postgres retain backend access.
  EXECUTE 'REVOKE ALL ON ALL TABLES IN SCHEMA net FROM PUBLIC, anon, authenticated, service_role';

  IF to_regclass('net.http_request_queue') IS NOT NULL THEN
    EXECUTE 'GRANT INSERT ON TABLE net.http_request_queue TO service_role';
  END IF;

  IF to_regclass('net._http_response') IS NOT NULL THEN
    EXECUTE 'GRANT SELECT ON TABLE net._http_response TO service_role';
  END IF;

  EXECUTE 'REVOKE ALL ON ALL SEQUENCES IN SCHEMA net FROM PUBLIC, anon, authenticated, service_role';
  EXECUTE 'GRANT USAGE ON ALL SEQUENCES IN SCHEMA net TO service_role';
END;
$secure_pg_net_access$;
