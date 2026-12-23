#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_fair_claim_cost_reduction.sql' -print -quit)"
TOPK_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_fair_topk_claim_optimization.sql' -print -quit)"
RECOVERY_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_fair_claim_timeout_recovery.sql' -print -quit)"
REGISTRY_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_activity_ledger_domain_fair_claims.sql' -print -quit)"
PROFILE_SEED_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_activity_ledger_domain_profile_seed.sql' -print -quit)"
CATEGORY_BACKFILL_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_activity_ledger_domain_category_backfill.sql' -print -quit)"
PRODUCT_BACKFILL_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_activity_ledger_domain_product_backfill.sql' -print -quit)"
CLAIM_FUNCTIONS_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_activity_ledger_domain_fair_claim_functions.sql' -print -quit)"

if [[ -z "$MIGRATION_FILE" || -z "$TOPK_MIGRATION_FILE" || -z "$RECOVERY_MIGRATION_FILE" \
  || -z "$REGISTRY_MIGRATION_FILE" || -z "$PROFILE_SEED_MIGRATION_FILE" \
  || -z "$CATEGORY_BACKFILL_MIGRATION_FILE" || -z "$PRODUCT_BACKFILL_MIGRATION_FILE" \
  || -z "$CLAIM_FUNCTIONS_MIGRATION_FILE" ]]; then
  echo "FAIL: complete staged activity-ledger migration set was not found" >&2
  exit 1
fi

# Keep the live RPCs unchanged until all registry/backfill stages are complete.
# Each psql migration runs in its own transaction so a timeout can be resumed
# from the first missing stage without leaving a half-installed claim function.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$TOPK_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$RECOVERY_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$REGISTRY_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$PROFILE_SEED_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$CATEGORY_BACKFILL_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$PRODUCT_BACKFILL_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$CLAIM_FUNCTIONS_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/domain-fair-claim-cost-reduction.sql"
