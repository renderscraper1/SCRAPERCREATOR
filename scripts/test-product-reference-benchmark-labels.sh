#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the disposable PostgreSQL test service}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_product_reference_benchmark_labels.sql' -print -quit)"
TEST_DATABASE="product_reference_benchmark_labels_test"
TEST_DATABASE_URL="${DATABASE_URL%/*}/${TEST_DATABASE}"

if [[ -z "$MIGRATION_FILE" || ! -f "$ROOT_DIR/tests/database/product-reference-benchmark-labels.sql" ]]; then
  echo "FAIL: product reference benchmark migration and SQL regression are required" >&2
  exit 1
fi

migration_bytes="$(wc -c < "$MIGRATION_FILE")"
if (( migration_bytes > 900000 )); then
  echo "FAIL: migration is ${migration_bytes} bytes; keep each migration below 900 KB" >&2
  exit 1
fi

cleanup() {
  psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS ${TEST_DATABASE} WITH (FORCE)" >/dev/null || true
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
  -c "DROP DATABASE IF EXISTS ${TEST_DATABASE} WITH (FORCE)" >/dev/null
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "CREATE DATABASE ${TEST_DATABASE}" >/dev/null

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/product-reference-benchmark-labels.sql"

echo "Product reference benchmark label schema and isolation tests passed."
