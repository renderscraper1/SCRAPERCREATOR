#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$(mktemp -d /tmp/scrapercreator-free-bridge.XXXXXX)"
STACK_STARTED=0
APP_PID=""

cleanup() {
  local exit_code=$?
  if [[ -n "$APP_PID" ]]; then kill "$APP_PID" >/dev/null 2>&1 || true; fi
  if (( STACK_STARTED == 1 )); then
    (cd "$WORK_DIR" && supabase stop --no-backup) >"$WORK_DIR/stop.log" 2>&1 || true
  fi
  if (( exit_code != 0 )); then
    echo "=== Temporary Supabase stack log (tail; tokens redacted) ===" >&2
    tail -n 100 "$WORK_DIR/start.log" 2>/dev/null | sed -E 's/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/[JWT REDACTED]/g; s/sb_(secret|publishable)_[A-Za-z0-9_-]+/[API KEY REDACTED]/g' >&2 || true
    echo "=== Agent console log (tail; tokens redacted) ===" >&2
    tail -n 80 "$WORK_DIR/app.log" 2>/dev/null | sed -E 's/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/[JWT REDACTED]/g; s/sb_(secret|publishable)_[A-Za-z0-9_-]+/[API KEY REDACTED]/g' >&2 || true
  fi
  rm -rf "$WORK_DIR"
  exit "$exit_code"
}
trap cleanup EXIT

mkdir -p "$WORK_DIR/supabase/migrations"
cp "$ROOT_DIR/tests/fixtures/free-bridge-e2e/config.toml" "$WORK_DIR/supabase/config.toml"

echo "Starting a disposable local Supabase Auth/Postgres/API stack (OAuth disabled)..."
STACK_STARTED=1
(
  cd "$WORK_DIR"
  supabase start --exclude realtime,storage,imgproxy,mailpit,studio,logflare,vector,supavisor
) >"$WORK_DIR/start.log" 2>&1

(
  cd "$WORK_DIR"
  supabase status -o env
) >"$WORK_DIR/status.env"
set -a
# shellcheck disable=SC1090
source "$WORK_DIR/status.env"
set +a

if [[ -z "${API_URL:-}" || -z "${DB_URL:-}" || -z "${SERVICE_ROLE_KEY:-}" ]]; then
  echo "Supabase status did not provide API_URL, DB_URL and SERVICE_ROLE_KEY." >&2
  exit 1
fi
if [[ -z "${PUBLISHABLE_KEY:-}" ]]; then PUBLISHABLE_KEY="${ANON_KEY:-}"; fi
if [[ -z "${PUBLISHABLE_KEY:-}" ]]; then
  echo "Supabase status did not provide PUBLISHABLE_KEY or ANON_KEY." >&2
  exit 1
fi
export API_URL DB_URL PUBLISHABLE_KEY SERVICE_ROLE_KEY

cat > "$WORK_DIR/extensions.sql" <<'SQL'
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
SQL
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$WORK_DIR/extensions.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$ROOT_DIR/supabase/migration-templates/agent_continuity_memory.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$ROOT_DIR/supabase/migrations/20261228050000_superbrain_thin_bootstrap.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$ROOT_DIR/supabase/migration-templates/agent_identity_gateway.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$ROOT_DIR/supabase/migration-templates/agent_shared_brain_api.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$ROOT_DIR/supabase/migrations/20261228091000_agent_task_assignment_isolation.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261228102222_agent_task_acceptance_authority.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261228102532_agent_task_submission_lifecycle.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261228114448_agent_coordinator_review_queue.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261228191716_agent_report_batch_manifest.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261228192558_agent_report_batch_fk_indexes.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/supabase/migrations/20261228194156_agent_report_batch_payload_lease_generation.sql"

npm --prefix "$ROOT_DIR/apps/agent-console" install --ignore-scripts --no-package-lock --no-audit --no-fund
VITE_SUPABASE_URL="$API_URL" \
VITE_SUPABASE_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" \
  npm --prefix "$ROOT_DIR/apps/agent-console" run build

(
  cd "$ROOT_DIR/apps/agent-console"
  npm run preview -- --host 127.0.0.1 --port 3000 --strictPort
) >"$WORK_DIR/app.log" 2>&1 &
APP_PID=$!

wait_for_http() {
  local url="$1"
  local expected="$2"
  local description="$3"
  for _ in $(seq 1 90); do
    local status
    status="$(curl -sS -o /dev/null -w '%{http_code}' "$url" 2>/dev/null || true)"
    if [[ "$status" == "$expected" ]]; then
      echo "Ready: $description"
      return 0
    fi
    sleep 2
  done
  echo "Timed out waiting for $description ($url; expected HTTP $expected)." >&2
  return 1
}
wait_for_http "http://127.0.0.1:3000/login" "200" "agent sign-in"
wait_for_http "http://127.0.0.1:3000/bridge" "200" "ChatGPT Free bridge SPA route"

export APP_URL="http://127.0.0.1:3000"
node "$ROOT_DIR/tests/agent-free-bridge-e2e.mjs"
echo "PASS: two independent identities completed the no-cost ChatGPT Free manual handoff with OAuth disabled."
