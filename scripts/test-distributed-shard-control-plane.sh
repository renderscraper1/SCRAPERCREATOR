#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_distributed_shard_control_plane.sql' -print -quit)"

if [[ -z "$MIGRATION_FILE" ]]; then
  echo "FAIL: distributed shard control-plane migration was not found" >&2
  exit 1
fi

INDEX_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_scraper_cluster_inbox_source_shard_index.sql' -print -quit)"

if [[ -z "$INDEX_MIGRATION_FILE" ]]; then
  echo "FAIL: distributed shard inbox foreign-key index migration was not found" >&2
  exit 1
fi

TEST_DATABASE_NAME="distributed_shard_control_plane_test"
ADMIN_DATABASE_URL="${DATABASE_URL%/*}/postgres"
TEST_DATABASE_URL="${DATABASE_URL%/*}/$TEST_DATABASE_NAME"

psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS $TEST_DATABASE_NAME WITH (FORCE)"
psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "CREATE DATABASE $TEST_DATABASE_NAME"
cleanup() {
  psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS $TEST_DATABASE_NAME WITH (FORCE)" >/dev/null
}
trap cleanup EXIT

# Install pgcrypto before any migration calls extensions.digest.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
CREATE SCHEMA IF NOT EXISTS extensions;
-- A prior harness may already have installed pgcrypto in public. IF NOT EXISTS
-- does not relocate an existing extension, so normalize its schema explicitly.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
DO $pgcrypto_schema$
DECLARE v_schema text;
BEGIN
  SELECT n.nspname INTO v_schema
  FROM pg_extension e
  JOIN pg_namespace n ON n.oid=e.extnamespace
  WHERE e.extname='pgcrypto';
  IF v_schema IS DISTINCT FROM 'extensions' THEN
    EXECUTE 'ALTER EXTENSION pgcrypto SET SCHEMA extensions';
  END IF;
END;
$pgcrypto_schema$;

DO $pgcrypto_ready$
BEGIN
  IF to_regprocedure('extensions.digest(bytea,text)') IS NULL THEN
    RAISE EXCEPTION 'pgcrypto_digest_not_installed_in_extensions';
  END IF;
END;
$pgcrypto_ready$;
SQL

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END;
$roles$;
SQL

# Create minimal product tables before compiling the inbox materializer,
# whose PL/pgSQL function references these relations during creation.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE IF NOT EXISTS public.product_extractions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  url text NOT NULL UNIQUE,
  domain text NOT NULL,
  platform text,
  ean text,
  ean_verified boolean NOT NULL DEFAULT false,
  name text,
  brand text,
  category text,
  subcategory text,
  image_url text,
  price numeric(14,4),
  currency text,
  status text NOT NULL DEFAULT 'partial',
  confidence numeric(5,4) NOT NULL DEFAULT 0,
  evidence jsonb NOT NULL DEFAULT '{}'::jsonb,
  ai_used boolean NOT NULL DEFAULT false,
  ai_model text,
  ai_input_tokens integer NOT NULL DEFAULT 0,
  ai_output_tokens integer NOT NULL DEFAULT 0,
  last_error text,
  fetched_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.product_enrichment_queue (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  url text NOT NULL UNIQUE REFERENCES public.product_extractions(url) ON UPDATE CASCADE ON DELETE CASCADE,
  domain text NOT NULL,
  page_excerpt text NOT NULL DEFAULT '',
  missing_fields jsonb NOT NULL DEFAULT '[]'::jsonb,
  ai_input_allowed boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'pending'
    CHECK(status IN ('pending','processing','completed','failed')),
  attempts integer NOT NULL DEFAULT 0,
  max_attempts integer NOT NULL DEFAULT 8,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  locked_at timestamptz,
  last_error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.product_extraction_queue (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  url text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'pending'
    CHECK(status IN ('pending','processing','completed','failed')),
  attempts integer NOT NULL DEFAULT 0,
  max_attempts integer NOT NULL DEFAULT 5,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  locked_at timestamptz,
  last_error text,
  cluster_category_context jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION public.product_extraction_queue_domain(p_url text)
RETURNS text LANGUAGE sql IMMUTABLE AS $function$
  SELECT lower(regexp_replace(split_part(split_part(p_url,'://',2),'/',1),'^www[.]','','i'));
$function$;
SQL

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$INDEX_MIGRATION_FILE"

# Configure the isolated canary domain allowlist after control-plane tables exist.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
ALTER TABLE public.scraper_cluster_config
  ADD COLUMN IF NOT EXISTS canary_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS canary_domains text[] NOT NULL DEFAULT '{}'::text[];
UPDATE public.scraper_cluster_config
SET canary_enabled=true,canary_domains=ARRAY['fixture-shop.example','distributed-enrichment-handoff.test','owner-enrichment-handoff.test']
WHERE singleton;
SQL

# Apply the existing durable result protocol before its enrichment policy extension.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261224012000_cluster_result_inbox_materializer.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261224030000_cluster_canary_product_dispatch.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261225002000_distributed_enrichment_handoff.sql"

# A legacy queue row may have no recorded AI-input policy. The migration must
# keep it denied rather than assigning NULL or silently granting permission.
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
INSERT INTO public.product_extractions(url,domain,evidence)
VALUES (
  'https://legacy-enrichment-policy.test/products/item-1',
  'legacy-enrichment-policy.test','{}'::jsonb
);
INSERT INTO public.product_enrichment_queue(
  url,domain,page_excerpt,missing_fields,ai_input_allowed,status
) VALUES (
  'https://legacy-enrichment-policy.test/products/item-1',
  'legacy-enrichment-policy.test','legacy excerpt','["brand"]'::jsonb,true,'pending'
);
SQL

psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261227101500_coordinator_enrichment_handoff.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $legacy_policy_backfill$
BEGIN
  IF (
    SELECT ai_input_allowed
    FROM public.product_enrichment_queue
    WHERE url='https://legacy-enrichment-policy.test/products/item-1'
  ) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'legacy enrichment without explicit AI-input evidence was not denied';
  END IF;
END;
$legacy_policy_backfill$;
SQL
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261227103000_distributed_enrichment_ai_policy.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261227213500_canonical_enrichment_result_digest.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/distributed-shard-control-plane.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/distributed-enrichment-handoff.sql"
psql "$TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/coordinator-enrichment-handoff.sql"
