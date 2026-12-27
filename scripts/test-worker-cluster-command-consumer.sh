#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the isolated PostgreSQL service}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP="$ROOT_DIR/supabase/migration-templates/worker_shard_bootstrap.sql"
OUTBOX="$ROOT_DIR/supabase/migrations/20261224014000_worker_cluster_result_outbox.sql"
CONSUMER="$ROOT_DIR/supabase/migrations/20261224030100_worker_cluster_command_consumer.sql"
HEARTBEAT_TIMEOUT="$ROOT_DIR/supabase/migrations/20261224070000_worker_heartbeat_dns_timeout.sql"
RUNTIME_READY="$ROOT_DIR/supabase/migrations/20261224080000_worker_runtime_readiness_capability.sql"
HEARTBEAT_TIMEOUT_30="$ROOT_DIR/supabase/migrations/20261224090000_worker_heartbeat_dns_timeout_30s.sql"
CATEGORY_CONTEXT="$ROOT_DIR/supabase/migrations/20261224100000_worker_cluster_category_context.sql"
ENRICHMENT_HANDOFF="$ROOT_DIR/supabase/migration-templates/worker_enrichment_handoff.sql"

for file in "$BOOTSTRAP" "$OUTBOX" "$CONSUMER" "$HEARTBEAT_TIMEOUT" "$RUNTIME_READY" "$HEARTBEAT_TIMEOUT_30" "$CATEGORY_CONTEXT" "$ENRICHMENT_HANDOFF"; do
  if [[ ! -f "$file" ]]; then echo "FAIL: required worker migration missing: $file" >&2; exit 1; fi
done

ADMIN_DATABASE_URL="${DATABASE_URL%/*}/postgres"
TEST_DATABASE_URL="${DATABASE_URL%/*}/worker_cluster_command_consumer_test"
psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS worker_cluster_command_consumer_test WITH (FORCE)"
psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "CREATE DATABASE worker_cluster_command_consumer_test"
cleanup() {
  psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS worker_cluster_command_consumer_test WITH (FORCE)" >/dev/null
}
trap cleanup EXIT

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END;
$roles$;

CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE IF NOT EXISTS vault.decrypted_secrets(
  name text PRIMARY KEY,
  decrypted_secret text NOT NULL
);
CREATE SCHEMA IF NOT EXISTS cron;
CREATE TABLE IF NOT EXISTS cron.job(
  jobid bigserial PRIMARY KEY,
  jobname text,
  schedule text,
  command text,
  active boolean NOT NULL DEFAULT true
);
CREATE OR REPLACE FUNCTION cron.schedule(jobname text, schedule text, command text)
RETURNS bigint LANGUAGE plpgsql AS $function$
DECLARE v_job_id bigint;
BEGIN
  INSERT INTO cron.job(jobname,schedule,command,active)
  VALUES ($1,$2,$3,true) RETURNING jobid INTO v_job_id;
  RETURN v_job_id;
END;
$function$;
CREATE OR REPLACE FUNCTION cron.alter_job(job_id bigint, active boolean)
RETURNS void LANGUAGE sql AS $function$
  UPDATE cron.job SET active=$2 WHERE jobid=$1
$function$;
CREATE OR REPLACE FUNCTION cron.unschedule(jobid bigint)
RETURNS boolean LANGUAGE plpgsql AS $function$
BEGIN DELETE FROM cron.job WHERE cron.job.jobid=$1; RETURN FOUND; END;
$function$;
CREATE SCHEMA IF NOT EXISTS net;
CREATE TABLE IF NOT EXISTS net.requests(
  request_id bigserial PRIMARY KEY,
  url text,
  headers jsonb,
  body jsonb,
  timeout_milliseconds integer
);
CREATE OR REPLACE FUNCTION net.http_post(
  url text,
  headers jsonb,
  body jsonb,
  timeout_milliseconds integer DEFAULT 5000
) RETURNS bigint LANGUAGE plpgsql AS $function$
DECLARE v_request_id bigint;
BEGIN
  INSERT INTO net.requests(url,headers,body,timeout_milliseconds)
  VALUES ($1,$2,$3,$4) RETURNING request_id INTO v_request_id;
  RETURN v_request_id;
END;
$function$;
SQL

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$BOOTSTRAP"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$OUTBOX"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$CONSUMER"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$HEARTBEAT_TIMEOUT"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$RUNTIME_READY"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$HEARTBEAT_TIMEOUT_30"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$CATEGORY_CONTEXT"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ENRICHMENT_HANDOFF"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/worker-cluster-command-consumer.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/worker-enrichment-handoff.sql"
