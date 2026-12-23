#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_fair_claim_cost_reduction.sql' -print -quit)"
TOPK_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_fair_topk_claim_optimization.sql' -print -quit)"
RECOVERY_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_fair_claim_timeout_recovery.sql' -print -quit)"
LEDGER_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_activity_ledger_domain_fair_claims.sql' -print -quit)"

if [[ -z "$MIGRATION_FILE" || -z "$TOPK_MIGRATION_FILE" || -z "$RECOVERY_MIGRATION_FILE" || -z "$LEDGER_MIGRATION_FILE" ]]; then
  echo "FAIL: domain-fair, top-k index, bounded recovery and rotating activity-ledger migrations are all required" >&2
  exit 1
fi

# The ledger-backed claim uses the domain/priority/FIFO expression index added
# by the top-k migration. Apply the same prerequisite stack as the top-k suite
# before measuring the replacement ledger-backed RPC; otherwise PostgreSQL
# performs 250 full queue scans and the benchmark measures an incomplete schema.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$TOPK_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$RECOVERY_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$LEDGER_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/domain-fair-claim-cost-reduction.sql"
