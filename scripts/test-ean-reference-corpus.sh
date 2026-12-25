#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASELINE_SCHEMA="$ROOT_DIR/tests/database/gtin-identity-verification-schema.sql"
CORPUS_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_corpus.sql' -print -quit)"
SPLIT_MIGRATION="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_ean_reference_ground_truth_splits.sql' -print -quit)"

if [[ ! -f "$BASELINE_SCHEMA" || -z "$CORPUS_MIGRATION" || -z "$SPLIT_MIGRATION" ]]; then
  echo "FAIL: GTIN fixture schema and both EAN reference migrations are required" >&2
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
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$BASELINE_SCHEMA"

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
ALTER TABLE public.product_extractions
  ADD COLUMN IF NOT EXISTS platform text,
  ADD COLUMN IF NOT EXISTS evidence jsonb NOT NULL DEFAULT '{}'::jsonb;
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$CORPUS_MIGRATION"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$SPLIT_MIGRATION"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/ean-reference-corpus.sql"
