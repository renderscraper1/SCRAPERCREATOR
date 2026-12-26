#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the disposable PostgreSQL CI service}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_agent_continuity_memory.sql' -print -quit)"
TEST_FILE="$ROOT_DIR/tests/database/agent-continuity-memory.sql"
TEST_DATABASE="scrapercreator_agent_continuity_test"
TEST_DATABASE_URL="${DATABASE_URL%/*}/$TEST_DATABASE"

if [[ -z "$MIGRATION_FILE" || ! -f "$TEST_FILE" ]]; then
  echo "FAIL: continuity migration and SQL regression are required" >&2
  exit 1
fi
migration_bytes="$(wc -c < "$MIGRATION_FILE")"
if (( migration_bytes > 900000 )); then
  echo "FAIL: migration is ${migration_bytes} bytes; keep each migration below 900 KB" >&2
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
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE IF EXISTS $TEST_DATABASE WITH (FORCE)" \
  -c "CREATE DATABASE $TEST_DATABASE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
CREATE SCHEMA IF NOT EXISTS private;
GRANT USAGE ON SCHEMA private TO service_role;
SQL

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$TEST_FILE"
echo "PASS: continuity startup, events, task queue, checkpoints and access controls"
