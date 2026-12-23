#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOPK_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_fair_topk_claim_optimization.sql' -print -quit)"
RECOVERY_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_fair_claim_timeout_recovery.sql' -print -quit)"
LEDGER_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_activity_ledger_domain_fair_claims.sql' -print -quit)"
LEDGER_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_activity_ledger_domain_fair_claims.sql' -print -quit)"

if [[ -z "$TOPK_MIGRATION_FILE" || -z "$RECOVERY_MIGRATION_FILE" || -z "$LEDGER_MIGRATION_FILE" ]]; then
  echo "FAIL: top-k, bounded recovery and rotating domain-ledger migrations must all exist" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$TOPK_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$RECOVERY_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$LEDGER_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$LEDGER_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/domain-fair-claim-cost-reduction.sql"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/domain-fair-claim-timeout-recovery.sql"
