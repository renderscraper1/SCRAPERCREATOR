#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the disposable PostgreSQL test service}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASELINE_SCHEMA="$ROOT_DIR/tests/database/gtin-identity-verification-schema.sql"
mapfile -t CORPUS_MIGRATIONS < <(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_corpus*.sql' -print | sort)
SPLIT_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_ground_truth_splits.sql' -print -quit)"
COLLECTOR_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_shadow_collection.sql' -print -quit)"
PG_NET_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_pg_net_private_access.sql' -print -quit)"
TEST_DATABASE="ean_reference_corpus_test"
TEST_DATABASE_URL="${DATABASE_URL%/*}/${TEST_DATABASE}"

if [[ ! -f "$BASELINE_SCHEMA" || ${#CORPUS_MIGRATIONS[@]} -ne 4 || -z "$SPLIT_MIGRATION" || -z "$COLLECTOR_MIGRATION" || -z "$PG_NET_MIGRATION" ]]; then
  echo "FAIL: GTIN fixture schema and EAN reference/access migrations are required" >&2
  exit 1
fi

# This regression runs late in a shared workflow. Use a dedicated disposable
# database so prior tests cannot leave global_products/product_extractions
# behind or influence the benchmark fixture.
cleanup() {
  psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS ${TEST_DATABASE} WITH (FORCE)" >/dev/null || true
}
trap cleanup EXIT

# Roles are cluster-wide, so create missing fixture roles through the maintenance DB.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END;
$roles$;
SQL

# Drop a stale disposable test database from an interrupted prior invocation.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE IF EXISTS ${TEST_DATABASE} WITH (FORCE)" >/dev/null
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "CREATE DATABASE ${TEST_DATABASE}" >/dev/null

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$BASELINE_SCHEMA"

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
ALTER TABLE public.product_extractions
  ADD COLUMN IF NOT EXISTS platform text,
  ADD COLUMN IF NOT EXISTS evidence jsonb NOT NULL DEFAULT '{}'::jsonb;
SQL

for migration in "${CORPUS_MIGRATIONS[@]}"; do
  migration_bytes="$(wc -c < "$migration")"
  if (( migration_bytes > 900000 )); then
    echo "FAIL: $migration is ${migration_bytes} bytes; keep each migration below 900 KB" >&2
    exit 1
  fi
  psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$migration"
done
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$SPLIT_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$COLLECTOR_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/ean-reference-corpus.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/ean-reference-shadow-collection.sql"

# Model the default pg_net grants in the disposable database. Production pg_net
# installs these objects itself; the migration must close client access while
# preserving the service_role backend path and postgres cron execution.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
CREATE SCHEMA net;
GRANT ALL ON SCHEMA net TO PUBLIC, anon, authenticated, service_role;
CREATE SEQUENCE net.http_request_queue_id_seq;
CREATE TABLE net.http_request_queue (
  id bigint PRIMARY KEY DEFAULT nextval('net.http_request_queue_id_seq'),
  method text NOT NULL,
  url text NOT NULL,
  headers jsonb NOT NULL DEFAULT '{}'::jsonb,
  body bytea,
  timeout_milliseconds integer
);
CREATE TABLE net._http_response (
  id bigint PRIMARY KEY,
  status_code integer,
  content_type text,
  headers jsonb,
  content text,
  timed_out boolean,
  error_msg text,
  created timestamptz DEFAULT now()
);
CREATE FUNCTION net.http_post(text,jsonb,jsonb,jsonb,integer)
RETURNS bigint LANGUAGE sql AS $function$ SELECT 1::bigint $function$;
GRANT ALL ON ALL TABLES IN SCHEMA net TO PUBLIC, anon, authenticated, service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA net TO PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA net TO PUBLIC, anon, authenticated, service_role;
SQL

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$PG_NET_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/pg-net-private-access.sql"
