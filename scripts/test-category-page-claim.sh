#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/category-page-claim.sql"

# Concurrency regression:
# Hold the oldest row in one domain open in a separate transaction. The claimant
# must SKIP LOCKED that row and must not fall through to a second page of the same
# domain (domain_rank=1 is selected before row locking).
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -q <<'SQL'
truncate test_claim.site_category_pages restart identity;
insert into test_claim.site_category_pages(domain,page_url,next_attempt_at,created_at,updated_at)
values
  ('lock-domain','lock-domain/first',now()-interval '2 hours',now()-interval '3 hours',now()-interval '3 hours'),
  ('lock-domain','lock-domain/second',now()-interval '1 hour',now()-interval '2 hours',now()-interval '2 hours'),
  ('other-domain','other-domain/first',now()-interval '30 minutes',now()-interval '1 hour',now()-interval '1 hour');
SQL

LOCKED_ID="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 -c "select id from test_claim.site_category_pages where page_url='lock-domain/first'")"
LOCKER_LOG="$(mktemp)"
CLAIM_OUTPUT="$(mktemp)"
cleanup() {
  rm -f "$LOCKER_LOG" "$CLAIM_OUTPUT"
}
trap cleanup EXIT

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -q \
  -c "begin; select id from test_claim.site_category_pages where id=$LOCKED_ID for update; select pg_sleep(2); commit;" \
  >"$LOCKER_LOG" 2>&1 &
LOCKER_PID=$!

sleep 0.4
psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -c "select domain from test_claim.claim_site_category_pages(4) order by domain" \
  >"$CLAIM_OUTPUT"

wait "$LOCKER_PID"

if grep -qx 'lock-domain' "$CLAIM_OUTPUT"; then
  echo "FAIL: concurrent claim fell through to another page in a locked domain" >&2
  cat "$CLAIM_OUTPUT" >&2
  exit 1
fi
if ! grep -qx 'other-domain' "$CLAIM_OUTPUT"; then
  echo "FAIL: SKIP LOCKED did not allow a different eligible domain to proceed" >&2
  cat "$CLAIM_OUTPUT" >&2
  exit 1
fi

SIBLING_STATUS="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 -c "select status from test_claim.site_category_pages where page_url='lock-domain/second'")"
if [[ "$SIBLING_STATUS" != "pending" ]]; then
  echo "FAIL: sibling page was claimed while the first page in its domain was locked" >&2
  exit 1
fi

echo "concurrent SKIP LOCKED / same-domain exclusion test passed"
