#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_distributed_shard_control_plane.sql' -print -quit)"

if [[ -z "$MIGRATION_FILE" ]]; then
  echo "FAIL: distributed shard control-plane migration was not found" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END;
$roles$;
SQL

INDEX_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_scraper_cluster_inbox_source_shard_index.sql' -print -quit)"

if [[ -z "$INDEX_MIGRATION_FILE" ]]; then
  echo "FAIL: distributed shard inbox foreign-key index migration was not found" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$INDEX_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/distributed-shard-control-plane.sql"
