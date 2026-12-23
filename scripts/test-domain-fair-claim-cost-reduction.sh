#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_fair_claim_cost_reduction.sql' -print -quit)"
LEDGER_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_activity_ledger_domain_fair_claims.sql' -print -quit)"

if [[ -z "$MIGRATION_FILE" || -z "$LEDGER_MIGRATION_FILE" ]]; then
  echo "FAIL: domain-fair claim and rotating activity-ledger migrations were not found" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$LEDGER_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/domain-fair-claim-cost-reduction.sql"
