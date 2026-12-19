#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_product_url_fallback_name_repair.sql' -print -quit)"

if [[ -z "$MIGRATION_FILE" ]]; then
  echo "FAIL: Supabase CLI-generated product URL fallback name repair migration was not found" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/product-url-fallback-repair-schema.sql"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/product-url-fallback-repair-seed.sql"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/product-url-fallback-repair.sql"

# Idempotency: applying the same repair a second time must not touch any more rows.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"

REMAINING_UUID_NAMES="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -c "select count(*) from public.product_extractions where name ~* '^[0-9a-f]{8} [0-9a-f]{4} [0-9a-f]{4} [0-9a-f]{4} [0-9a-f]{12}$' and evidence->'name'->'repair'->>'method' = 'terminal_uuid_slug_repair'")"

if [[ "$REMAINING_UUID_NAMES" != "0" ]]; then
  echo "FAIL: idempotent repair left $REMAINING_UUID_NAMES repaired UUID-shaped names" >&2
  exit 1
fi

echo "conservative terminal UUID URL fallback repair and idempotency tests passed"
