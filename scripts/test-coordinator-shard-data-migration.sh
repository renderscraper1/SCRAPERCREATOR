#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to the isolated PostgreSQL service}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_worker_shard_bootstrap.sql' -print -quit)"
COORDINATOR_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_coordinator_shard_data_migration.sql' -print -quit)"
if [[ -z "$BOOTSTRAP" || -z "$COORDINATOR_MIGRATION" ]]; then
  echo "FAIL: worker bootstrap or coordinator shard data migration was not found" >&2
  exit 1
fi

ADMIN_DATABASE_URL="${DATABASE_URL%/*}/postgres"
TEST_DATABASE_URL="${DATABASE_URL%/*}/coordinator_shard_data_migration_test"
psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS coordinator_shard_data_migration_test WITH (FORCE)"
psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "CREATE DATABASE coordinator_shard_data_migration_test"
cleanup() {
  psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS coordinator_shard_data_migration_test WITH (FORCE)" >/dev/null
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

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$BOOTSTRAP"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE IF NOT EXISTS vault.decrypted_secrets(
  name text PRIMARY KEY,
  decrypted_secret text NOT NULL
);
SQL
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$COORDINATOR_MIGRATION"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/coordinator-shard-data-migration.sql"

# Apply the final reconciliation barrier after the base coordinator migration test.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261223121000_shard_data_migration_reconciliation_barrier.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/tests/database/shard-data-migration-reconciliation-barrier.sql"

# Apply change capture only after the base coordinator migration and receipt barrier.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261224003000_shard_data_migration_delta_capture.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/tests/database/shard-data-migration-delta-capture.sql"
# Build the distributed control-plane schema before applying its result materializer.
# The inbox table and shard registry are prerequisites for the materializer migration.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261223041324_distributed_shard_control_plane.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261223043000_scraper_cluster_inbox_source_shard_index.sql"

# Apply and test the idempotent result inbox materializer only after its base tables exist.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261224012000_cluster_result_inbox_materializer.sql"
# Keep terminal blocked-store failures terminal in the coordinator queue.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261224015000_cluster_result_terminal_failures.sql"
# Route distributed partial extraction evidence into the coordinator's
# existing enrichment queue without copying AI credentials to workers.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261225002000_distributed_enrichment_handoff.sql"
# The independent coordinator test database must use the same fail-closed AI-input
# policy migration as the main control-plane harness before compiling ROWTYPE tests.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261227103000_distributed_enrichment_ai_policy.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/tests/database/cluster-result-inbox-materializer.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/tests/database/distributed-enrichment-handoff.sql"

# Apply and test domain-scoped product dispatch while global distribution remains off.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261224030000_cluster_canary_product_dispatch.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261224080001_cluster_canary_runtime_readiness.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261224100001_cluster_dispatch_category_context.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/tests/database/cluster-canary-product-dispatch.sql"

# Verify the bounded status-only snapshot RPC and its privilege boundary.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261224020000_shard_data_migration_status_snapshot.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/tests/database/shard-data-migration-status-snapshot.sql"

# Verify lossless source JSONB digest and worker transport envelope.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261224021000_shard_data_migration_export_transport.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/tests/database/shard-data-migration-export-transport.sql"

# Require exact physical worker primary-key parity in the final reconciliation barrier.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/supabase/migrations/20261224022100_shard_data_migration_worker_keyset_barrier.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -f "$ROOT_DIR/tests/database/shard-data-migration-worker-keyset-barrier.sql"
