#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_strategy_outcome_diagnostics.sql' -print -quit)"
if [[ -z "$MIGRATION_FILE" ]]; then
  echo "FAIL: strategy outcome diagnostics migration was not found" >&2
  exit 1
fi

TEST_DATABASE="strategy_outcome_diagnostics_test"
ADMIN_DATABASE_URL="${DATABASE_URL%/*}/postgres"
TEST_DATABASE_URL="${DATABASE_URL%/*}/$TEST_DATABASE"

dropdb --if-exists --maintenance-db="$ADMIN_DATABASE_URL" "$TEST_DATABASE"
createdb --maintenance-db="$ADMIN_DATABASE_URL" "$TEST_DATABASE"
cleanup() {
  dropdb --if-exists --maintenance-db="$ADMIN_DATABASE_URL" "$TEST_DATABASE" >/dev/null 2>&1 || true
}
trap cleanup EXIT

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/strategy-outcome-diagnostics-schema.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/strategy-outcome-diagnostics.sql"

echo "strategy outcome diagnostics security and classification regression passed"
