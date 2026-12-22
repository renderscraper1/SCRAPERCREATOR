#!/usr/bin/env bash
set -euo pipefail

: "\${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "\${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_site_product_candidate_admission_performance.sql' -print -quit)"

if [[ -z "$MIGRATION_FILE" ]]; then
  echo "FAIL: Supabase CLI-generated candidate-admission migration was not found" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/site-product-candidate-admission-schema.sql"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/site-product-candidate-admission.sql"

# Hold the production admission advisory lock in a separate transaction.
# A second worker must return 0 immediately rather than waiting for the lock
# until its PostgREST statement timeout (the production incident).
LOCKER_LOG="$(mktemp)"
LOCK_READY="$(mktemp)"
CLAIM_OUTPUT="$(mktemp)"
rm -f "$LOCK_READY"

cleanup() {
  rm -f "$LOCKER_LOG" "$LOCK_READY" "$CLAIM_OUTPUT"
}
trap cleanup EXIT

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -q >"$LOCKER_LOG" 2>&1 <<SQL &
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));
\\! touch "$LOCK_READY"
SELECT pg_sleep(3);
COMMIT;
SQL
LOCKER_PID=$!

for attempt in $(seq 1 50); do
  [[ -f "$LOCK_READY" ]] && break
  sleep 0.1
done

if [[ ! -f "$LOCK_READY" ]]; then
  echo "FAIL: concurrent lock holder did not acquire the admission lock" >&2
  cat "$LOCKER_LOG" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -c "SET statement_timeout='500ms'; SELECT public.admit_site_product_candidates(5,10000)" \
  >"$CLAIM_OUTPUT"

wait "$LOCKER_PID"

if [[ "$(tail -n 1 "$CLAIM_OUTPUT")" != "0" ]]; then
  echo "FAIL: a contending worker must return 0 without waiting for the global admission lock" >&2
  cat "$CLAIM_OUTPUT" >&2
  exit 1
fi

echo "non-blocking product-candidate admission lock test passed"
