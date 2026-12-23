#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONSENSUS_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_gtin_peer_attribute_consensus.sql' -print -quit)"
CONSENSUS_FIX_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_fix_recursive_gtin_attribute_view.sql' -print -quit)"
TARGETED_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_product_enrichment_context_by_url.sql' -print -quit)"

if [[ -z "$CONSENSUS_MIGRATION_FILE" || -z "$CONSENSUS_FIX_MIGRATION_FILE" || -z "$TARGETED_MIGRATION_FILE" ]]; then
  echo "FAIL: GTIN consensus, recursion fix and targeted enrichment context migrations are required" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END;
$roles$;

DROP VIEW IF EXISTS public.global_product_offers CASCADE;
DROP VIEW IF EXISTS public.product_extractions_enriched CASCADE;
DROP VIEW IF EXISTS public.global_product_attribute_consensus CASCADE;
DROP TABLE IF EXISTS public.gtin_identity_fixture_baseline CASCADE;
DROP TABLE IF EXISTS public.product_extractions CASCADE;
DROP TABLE IF EXISTS public.product_identity_candidates CASCADE;
DROP TABLE IF EXISTS public.global_products CASCADE;
DROP FUNCTION IF EXISTS public.sync_product_global_identity() CASCADE;
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/gtin-identity-verification-schema.sql"

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
ALTER TABLE public.product_extractions
  ADD COLUMN IF NOT EXISTS platform text,
  ADD COLUMN IF NOT EXISTS subcategory text,
  ADD COLUMN IF NOT EXISTS image_url text,
  ADD COLUMN IF NOT EXISTS price numeric,
  ADD COLUMN IF NOT EXISTS currency text,
  ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'complete',
  ADD COLUMN IF NOT EXISTS confidence numeric NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS evidence jsonb NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS ai_used boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS ai_model text,
  ADD COLUMN IF NOT EXISTS ai_input_tokens integer,
  ADD COLUMN IF NOT EXISTS ai_output_tokens integer,
  ADD COLUMN IF NOT EXISTS last_error text,
  ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

DROP VIEW IF EXISTS public.global_product_offers CASCADE;
DROP VIEW IF EXISTS public.product_extractions_enriched CASCADE;
DROP VIEW IF EXISTS public.global_product_attribute_consensus CASCADE;
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$CONSENSUS_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$CONSENSUS_FIX_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$TARGETED_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/product-enrichment-context-seed.sql"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/product-enrichment-context.sql"
