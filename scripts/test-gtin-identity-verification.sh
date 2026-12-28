#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_gtin_identity_proof_gate.sql' -print -quit)"
TEMPLATE_FILE="$ROOT_DIR/supabase/migration-templates/gtin_identity_proof_gate.sql"

if [[ -z "$MIGRATION_FILE" ]]; then
  echo "FAIL: GTIN identity proof gate migration was not found" >&2
  exit 1
fi
if [[ ! -f "$TEMPLATE_FILE" ]]; then
  echo "FAIL: GTIN identity proof gate template was not found" >&2
  exit 1
fi
if ! cmp -s "$MIGRATION_FILE" "$TEMPLATE_FILE"; then
  echo "FAIL: GTIN identity migration and template differ; refusing to apply either file." >&2
  diff -u "$TEMPLATE_FILE" "$MIGRATION_FILE" || true
  exit 1
fi
echo "PASS: GTIN migration and template are byte-for-byte identical"

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END;
$roles$;
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/gtin-identity-verification-schema.sql"

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
GRANT ALL ON public.global_products, public.product_identity_candidates, public.product_extractions TO service_role;
GRANT SELECT ON public.global_product_attribute_consensus, public.product_extractions_enriched, public.global_product_offers TO service_role;
GRANT EXECUTE ON FUNCTION public.is_valid_global_gtin(text), public.normalize_product_identity(text) TO service_role;
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/gtin-identity-verification.sql"
