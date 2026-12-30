#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the disposable PostgreSQL CI service}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_agent_continuity_memory.sql' -print -quit)"
STARTUP_MIGRATION_FILE="$ROOT_DIR/supabase/migrations/20261228050000_superbrain_thin_bootstrap.sql"
IDENTITY_MIGRATION_FILE="$ROOT_DIR/supabase/migration-templates/agent_identity_gateway.sql"
API_MIGRATION_FILE="$ROOT_DIR/supabase/migration-templates/agent_shared_brain_api.sql"
ASSIGNMENT_MIGRATION_FILE="$ROOT_DIR/supabase/migrations/20261228091000_agent_task_assignment_isolation.sql"
AUTHORITY_MIGRATION_FILE="$ROOT_DIR/supabase/migrations/20261228102222_agent_task_acceptance_authority.sql"
LIFECYCLE_MIGRATION_FILE="$ROOT_DIR/supabase/migrations/20261228102532_agent_task_submission_lifecycle.sql"
REVIEW_MIGRATION_FILE="$ROOT_DIR/supabase/migrations/20261228114448_agent_coordinator_review_queue.sql"
REVIEW_ACL_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_agent_review_rpc_service_role_acl.sql' -print -quit)"
MANIFEST_MIGRATION_FILE="$ROOT_DIR/supabase/migrations/20261228191716_agent_report_batch_manifest.sql"
SNAPSHOT_MIGRATION_FILE="$ROOT_DIR/supabase/migrations/20261230010000_agent_context_snapshots.sql"
ACCEPTED_EVIDENCE_MIGRATION_FILE="$ROOT_DIR/supabase/migrations/20261230015059_agent_accepted_report_evidence.sql"
GATEWAY_SCHEMA_REVOKE_MIGRATION_FILE="$ROOT_DIR/supabase/migrations/20261230022923_agent_gateway_owner_schema_create_revoke.sql"
REVIEW_TEST_FILE="$ROOT_DIR/tests/database/agent-coordinator-review-queue.sql"
MANIFEST_TEST_FILE="$ROOT_DIR/tests/database/agent-report-batch-manifest.sql"
REGISTRY_TEST_FILE="$ROOT_DIR/tests/database/agent-identity-gateway.sql"
API_TEST_FILE="$ROOT_DIR/tests/database/agent-shared-brain-api.sql"
TEST_DATABASE="scrapercreator_agent_identity_test"
TEST_DATABASE_URL="${DATABASE_URL%/*}/$TEST_DATABASE"

if [[ -z "$BASE_MIGRATION_FILE" || ! -f "$STARTUP_MIGRATION_FILE" || -z "$IDENTITY_MIGRATION_FILE" || -z "$API_MIGRATION_FILE" || ! -f "$ASSIGNMENT_MIGRATION_FILE" || ! -f "$AUTHORITY_MIGRATION_FILE" || ! -f "$LIFECYCLE_MIGRATION_FILE" || ! -f "$REVIEW_MIGRATION_FILE" || -z "$REVIEW_ACL_MIGRATION_FILE" || ! -f "$REVIEW_ACL_MIGRATION_FILE" || ! -f "$MANIFEST_MIGRATION_FILE" || ! -f "$SNAPSHOT_MIGRATION_FILE" || ! -f "$ACCEPTED_EVIDENCE_MIGRATION_FILE" || ! -f "$GATEWAY_SCHEMA_REVOKE_MIGRATION_FILE" || ! -f "$REVIEW_TEST_FILE" || ! -f "$MANIFEST_TEST_FILE" || ! -f "$REGISTRY_TEST_FILE" || ! -f "$API_TEST_FILE" ]]; then
  echo "FAIL: continuity, startup, identity, review ACL and API migrations plus registry, review-queue, manifest and shared-brain SQL regressions are required" >&2
  exit 1
fi

for migration in "$BASE_MIGRATION_FILE" "$STARTUP_MIGRATION_FILE" "$IDENTITY_MIGRATION_FILE" "$API_MIGRATION_FILE" "$ASSIGNMENT_MIGRATION_FILE"; do
  migration_bytes="$(wc -c < "$migration")"
  if (( migration_bytes > 900000 )); then
    echo "FAIL: migration $migration is ${migration_bytes} bytes; keep each migration below 900 KB" >&2
    exit 1
  fi
done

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
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE IF EXISTS $TEST_DATABASE WITH (FORCE)" \
  -c "CREATE DATABASE $TEST_DATABASE"

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
CREATE SCHEMA auth;
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE TABLE auth.users (id uuid PRIMARY KEY);
GRANT ALL ON auth.users TO service_role;
CREATE OR REPLACE FUNCTION auth.uid()
RETURNS uuid
LANGUAGE sql
STABLE
AS $function$
  SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
$function$;
GRANT USAGE ON SCHEMA auth TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.uid() TO authenticated, service_role;
CREATE SCHEMA IF NOT EXISTS private;
GRANT USAGE ON SCHEMA private TO service_role;
SQL

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$BASE_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$STARTUP_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$IDENTITY_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$API_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ASSIGNMENT_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$AUTHORITY_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$LIFECYCLE_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$REVIEW_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$REVIEW_ACL_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MANIFEST_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$SNAPSHOT_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ACCEPTED_EVIDENCE_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$GATEWAY_SCHEMA_REVOKE_MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261228192558_agent_report_batch_fk_indexes.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261228194156_agent_report_batch_payload_lease_generation.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$REGISTRY_TEST_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$API_TEST_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$REVIEW_TEST_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MANIFEST_TEST_FILE"

echo "PASS: authenticated shared-brain API, identity binding, capability enforcement, lease fencing, idempotency, attributed writes and closed-by-default ACL"
