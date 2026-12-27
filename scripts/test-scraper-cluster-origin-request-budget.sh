#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTROL_PLANE="$ROOT_DIR/supabase/migrations/20261223041324_distributed_shard_control_plane.sql"
MIGRATION="$ROOT_DIR/supabase/migrations/20261226223000_scraper_cluster_origin_request_budget.sql"

for file in "$CONTROL_PLANE" "$MIGRATION" "$ROOT_DIR/tests/database/scraper-cluster-origin-request-budget.sql"; do
  if [[ ! -f "$file" ]]; then
    echo "FAIL: required origin request budget test file missing: $file" >&2
    exit 1
  fi
done

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END;
$roles$;

CREATE TABLE IF NOT EXISTS public.product_extraction_queue (
  id uuid PRIMARY KEY,
  url text NOT NULL,
  status text NOT NULL,
  attempts integer NOT NULL DEFAULT 0,
  max_attempts integer NOT NULL DEFAULT 5,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  locked_at timestamptz,
  last_error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

DO $helper$
BEGIN
  IF to_regprocedure('public.product_extraction_queue_domain(text)') IS NULL THEN
    EXECUTE $ddl$
      CREATE FUNCTION public.product_extraction_queue_domain(p_url text)
      RETURNS text LANGUAGE sql IMMUTABLE AS $function$
        SELECT lower(regexp_replace(split_part(split_part(p_url, '/', 3), ':', 1), '^www[.]', ''))
      $function$
    $ddl$;
  END IF;
END;
$helper$;
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$CONTROL_PLANE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/scraper-cluster-origin-request-budget.sql"

# Exercise concurrent calls from separate PostgreSQL sessions. The row lock
# must grant exactly one request slot for the same origin.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -c \
  "DELETE FROM public.scraper_cluster_origin_request_budgets WHERE domain='origin-budget-concurrency.example'" >/dev/null
TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT
pids=()
for worker in 1 2 3 4; do
  psql "$DATABASE_URL" -X -A -t -v ON_ERROR_STOP=1 -c \
    "SELECT public.reserve_scraper_cluster_origin_request('origin-budget-concurrency.example',5000,'{}'::jsonb)" \
    > "$TMP_DIR/$worker.json" &
  pids+=("$!")
done
for pid in "${pids[@]}"; do
  wait "$pid"
done
granted_count="$(grep -h -o '"granted": true' "$TMP_DIR"/*.json | wc -l | tr -d ' ')"
if [[ "$granted_count" != "1" ]]; then
  echo "FAIL: expected exactly one concurrent grant, received $granted_count" >&2
  cat "$TMP_DIR"/*.json >&2
  exit 1
fi
echo "PASS: concurrent origin reservations grant exactly one request slot"
