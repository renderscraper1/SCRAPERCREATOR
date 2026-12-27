#!/usr/bin/env bash
set -euo pipefail

: "\${DATABASE_URL:?DATABASE_URL must point to the disposable PostgreSQL test service}"

ROOT_DIR="$(cd "$(dirname "\${BASH_SOURCE[0]}")/.." && pwd)"
BASE_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_product_reference_benchmark_labels.sql' -print -quit)"
WORKFLOW_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_product_reference_annotation_workflow.sql' -print -quit)"
TEST_SQL="$ROOT_DIR/tests/database/product-reference-annotation-workflow.sql"
TEST_DATABASE="product_reference_annotation_workflow_test"
TEST_DATABASE_URL="\${DATABASE_URL%/*}/$TEST_DATABASE"

if [[ -z "$BASE_MIGRATION" || -z "$WORKFLOW_MIGRATION" || ! -f "$TEST_SQL" ]]; then
  echo "FAIL: base labels migration, annotation workflow migration and SQL regression are required" >&2
  exit 1
fi

for migration_file in "$BASE_MIGRATION" "$WORKFLOW_MIGRATION"; do
  migration_bytes="$(wc -c < "$migration_file")"
  if (( migration_bytes > 900000 )); then
    echo "FAIL: migration $migration_file is \${migration_bytes} bytes; maximum is 900 KB" >&2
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
ALTER ROLE service_role BYPASSRLS;
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE IF EXISTS $TEST_DATABASE WITH (FORCE)" >/dev/null
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "CREATE DATABASE $TEST_DATABASE" >/dev/null

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$BASE_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$WORKFLOW_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$TEST_SQL"

echo "Independent product reference annotation workflow tests passed."
