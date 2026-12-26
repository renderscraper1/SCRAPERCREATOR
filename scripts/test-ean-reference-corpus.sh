#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the disposable PostgreSQL test service}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASELINE_SCHEMA="$ROOT_DIR/tests/database/gtin-identity-verification-schema.sql"
mapfile -t CORPUS_MIGRATIONS < <(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_corpus*.sql' -print | sort)
SPLIT_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_ground_truth_splits.sql' -print -quit)"
COLLECTOR_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_shadow_collection.sql' -print -quit)"
PERFORMANCE_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_shadow_collection_performance.sql' -print -quit)"
PLATFORM_FAIR_CLAIMS_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_shadow_platform_fair_claims.sql' -print -quit)"
ROUND_ROBIN_CLAIMS_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_platform_round_robin_claims.sql' -print -quit)"
DOMAIN_NOVELTY_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_domain_novelty_claims.sql' -print -quit)"
VARIANT_SCOPE_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_variant_scope_benchmark.sql' -print -quit)"
CONSENSUS_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_consensus_benchmark.sql' -print -quit)"
TEST_DATABASE="ean_reference_corpus_test"
TEST_DATABASE_URL="${DATABASE_URL%/*}/${TEST_DATABASE}"

if [[ ! -f "$BASELINE_SCHEMA" || ${#CORPUS_MIGRATIONS[@]} -ne 4 || -z "$SPLIT_MIGRATION" || -z "$COLLECTOR_MIGRATION" || -z "$PERFORMANCE_MIGRATION" || -z "$PLATFORM_FAIR_CLAIMS_MIGRATION" || -z "$ROUND_ROBIN_CLAIMS_MIGRATION" || -z "$DOMAIN_NOVELTY_MIGRATION" || -z "$VARIANT_SCOPE_MIGRATION" || -z "$CONSENSUS_MIGRATION" ]]; then
  echo "FAIL: GTIN fixture schema and both EAN reference migrations are required" >&2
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
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$PERFORMANCE_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$PLATFORM_FAIR_CLAIMS_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROUND_ROBIN_CLAIMS_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$DOMAIN_NOVELTY_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$VARIANT_SCOPE_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$CONSENSUS_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/ean-reference-corpus.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/ean-reference-shadow-collection.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/ean-reference-consensus.sql"
