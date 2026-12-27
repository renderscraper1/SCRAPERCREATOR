#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the disposable PostgreSQL test service}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_product_reference_benchmark_labels.sql' -print -quit)"
ANNOTATION_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_product_reference_annotation_workflow.sql' -print -quit)"
REVIEWER_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_product_reference_benchmark_reviewers.sql' -print -quit)"
TEST_SQL="$ROOT_DIR/tests/database/product-reference-benchmark-reviewers.sql"
TEST_DATABASE="product_reference_benchmark_reviewers_test"
TEST_DATABASE_URL="${DATABASE_URL%/*}/$TEST_DATABASE"

if [[ -z "$BASE_MIGRATION" || -z "$ANNOTATION_MIGRATION" || -z "$REVIEWER_MIGRATION" || ! -f "$TEST_SQL" ]]; then
  echo "FAIL: benchmark labels, annotation workflow, reviewer migrations and SQL test are required" >&2
  exit 1
fi

cleanup() {
  psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS $TEST_DATABASE WITH (FORCE)" >/dev/null || true
}
trap cleanup EXIT

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END;
$roles$;
ALTER ROLE service_role BYPASSRLS;
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE IF EXISTS $TEST_DATABASE WITH (FORCE)" >/dev/null
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "CREATE DATABASE $TEST_DATABASE" >/dev/null

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
CREATE SCHEMA auth;
CREATE TABLE auth.users (
  id uuid PRIMARY KEY
);
CREATE OR REPLACE FUNCTION auth.uid()
RETURNS uuid
LANGUAGE sql
STABLE
AS $function$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true),'')::uuid;
$function$;
GRANT USAGE ON SCHEMA auth TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.uid() TO authenticated, service_role;
SQL

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$BASE_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ANNOTATION_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$REVIEWER_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$TEST_SQL"

echo "Authenticated benchmark reviewer identity tests passed."
