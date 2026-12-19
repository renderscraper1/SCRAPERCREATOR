#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_domain_aware_product_extraction_claim.sql' -print -quit)"

if [[ -z "$MIGRATION_FILE" ]]; then
  echo "FAIL: Supabase CLI-generated domain_aware_product_extraction_claim migration was not found" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/product-extraction-claim-schema.sql"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/product-extraction-claim.sql"

# Concurrency regression: lock the oldest URL in one domain and prove that the
# scheduler skips that row and does not fall through to a sibling in the same
# domain, while a different domain remains claimable.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -q <<'SQL'
TRUNCATE public.product_extraction_queue;
INSERT INTO public.product_extraction_queue(
  url,status,attempts,max_attempts,next_attempt_at,created_at,updated_at
)
VALUES
 ('https://lock-domain.example/product/first','pending',0,3,now()-interval '2 hours',
  now()-interval '3 hours',now()-interval '3 hours'),
 ('https://lock-domain.example/product/second','pending',0,3,now()-interval '1 hour',
  now()-interval '2 hours',now()-interval '2 hours'),
 ('https://other-domain.example/product/first','pending',0,3,now()-interval '30 minutes',
  now()-interval '1 hour',now()-interval '1 hour');
SQL

LOCKED_ID="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1   -c "select id from public.product_extraction_queue where url='https://lock-domain.example/product/first'")"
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
SELECT id FROM public.product_extraction_queue WHERE id='$LOCKED_ID' FOR UPDATE;
\\! touch "$LOCK_READY"
SELECT pg_sleep(2);
COMMIT;
SQL
LOCKER_PID=$!

for attempt in $(seq 1 50); do
  [[ -f "$LOCK_READY" ]] && break
  sleep 0.1
done

if [[ ! -f "$LOCK_READY" ]]; then
  echo "FAIL: concurrent lock holder did not acquire its row lock" >&2
  cat "$LOCKER_LOG" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1   -c "select public.product_extraction_queue_domain(url) from public.claim_product_extraction_jobs(4)"   >"$CLAIM_OUTPUT"

wait "$LOCKER_PID"

if grep -qx 'lock-domain.example' "$CLAIM_OUTPUT"; then
  echo "FAIL: concurrent claim fell through to another URL in a locked domain" >&2
  cat "$CLAIM_OUTPUT" >&2
  exit 1
fi
if ! grep -qx 'other-domain.example' "$CLAIM_OUTPUT"; then
  echo "FAIL: SKIP LOCKED did not allow a different eligible domain to proceed" >&2
  cat "$CLAIM_OUTPUT" >&2
  exit 1
fi

SIBLING_STATUS="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1   -c "select status from public.product_extraction_queue where url='https://lock-domain.example/product/second'")"
if [[ "$SIBLING_STATUS" != "pending" ]]; then
  echo "FAIL: sibling URL was claimed while the first URL in its domain was locked" >&2
  exit 1
fi

echo "concurrent product extraction SKIP LOCKED / same-domain exclusion test passed"
