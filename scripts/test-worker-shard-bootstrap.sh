#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the isolated PostgreSQL service}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_worker_shard_bootstrap.sql' -print -quit)"
if [[ -z "$MIGRATION_FILE" ]]; then
  echo "FAIL: worker shard bootstrap migration was not found" >&2
  exit 1
fi

ADMIN_DATABASE_URL="${DATABASE_URL%/*}/postgres"
TEST_DATABASE_URL="${DATABASE_URL%/*}/worker_shard_bootstrap_test"

psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS worker_shard_bootstrap_test WITH (FORCE)"
psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "CREATE DATABASE worker_shard_bootstrap_test"

cleanup() {
  psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS worker_shard_bootstrap_test WITH (FORCE)" >/dev/null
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
SQL

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/worker-shard-bootstrap.sql"
