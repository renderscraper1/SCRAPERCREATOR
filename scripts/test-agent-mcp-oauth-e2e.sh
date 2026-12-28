#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$(mktemp -d /tmp/scrapercreator-mcp-oauth.XXXXXX)"
STACK_STARTED=0
FUNCTION_PID=""
CONSOLE_PID=""

cleanup() {
  local exit_code=$?
  if [[ -n "$CONSOLE_PID" ]]; then kill "$CONSOLE_PID" >/dev/null 2>&1 || true; fi
  if [[ -n "$FUNCTION_PID" ]]; then kill "$FUNCTION_PID" >/dev/null 2>&1 || true; fi
  if (( STACK_STARTED == 1 )); then
    (cd "$WORK_DIR" && supabase stop --no-backup) >"$WORK_DIR/stop.log" 2>&1 || true
  fi
  if (( exit_code != 0 )); then
    echo "=== Supabase local stack log (tail; tokens redacted) ===" >&2
    tail -n 100 "$WORK_DIR/start.log" 2>/dev/null | sed -E 's/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/[JWT REDACTED]/g; s/sb_(secret|publishable)_[A-Za-z0-9_-]+/[API KEY REDACTED]/g' >&2 || true
    echo "=== Edge Function log (tail; tokens redacted) ===" >&2
    tail -n 100 "$WORK_DIR/functions.log" 2>/dev/null | sed -E 's/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/[JWT REDACTED]/g; s/sb_(secret|publishable)_[A-Za-z0-9_-]+/[API KEY REDACTED]/g' >&2 || true
    echo "=== Agent console log (tail; tokens redacted) ===" >&2
    tail -n 80 "$WORK_DIR/console.log" 2>/dev/null | sed -E 's/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/[JWT REDACTED]/g; s/sb_(secret|publishable)_[A-Za-z0-9_-]+/[API KEY REDACTED]/g' >&2 || true
  fi
  rm -rf "$WORK_DIR"
  exit "$exit_code"
}
trap cleanup EXIT

mkdir -p \
  "$WORK_DIR/supabase/migrations" \
  "$WORK_DIR/supabase/functions/agent-shared-brain-mcp"

cp "$ROOT_DIR/tests/fixtures/mcp-oauth-e2e/config.toml" "$WORK_DIR/supabase/config.toml"
cp "$ROOT_DIR/deno.json" "$WORK_DIR/deno.json"
cp "$ROOT_DIR/package.json" "$WORK_DIR/package.json"
cp "$ROOT_DIR/supabase/functions/agent-shared-brain-mcp/index.ts" \
  "$WORK_DIR/supabase/functions/agent-shared-brain-mcp/index.ts"

# Generate a disposable ES256 JWK in the temporary project; never commit or reuse it.
(cd "$WORK_DIR" && supabase gen signing-key --algorithm ES256)

echo "Starting isolated Supabase Auth/Postgres/Kong/Edge Runtime stack with OAuth and ES256 defaults..."
STACK_STARTED=1
(
  cd "$WORK_DIR"
  supabase start --exclude realtime,storage,imgproxy,mailpit,studio,logflare,vector,supavisor
) >"$WORK_DIR/start.log" 2>&1

(
  cd "$WORK_DIR"
  supabase status -o env
) >"$WORK_DIR/status.env"
# Values are generated only by this disposable local CLI stack. Keep them in-process
# and never print the status file: it contains local test API keys.
set -a
# shellcheck disable=SC1090
source "$WORK_DIR/status.env"
set +a

if [[ -z "$API_URL" || -z "$DB_URL" || -z "$SERVICE_ROLE_KEY" ]]; then
  echo "Supabase status did not provide API_URL, DB_URL and SERVICE_ROLE_KEY." >&2
  exit 1
fi
if [[ -z "$PUBLISHABLE_KEY" ]]; then
  PUBLISHABLE_KEY="$ANON_KEY"
fi
if [[ -z "$PUBLISHABLE_KEY" ]]; then
  echo "Supabase status did not provide PUBLISHABLE_KEY or ANON_KEY." >&2
  exit 1
fi
export API_URL DB_URL PUBLISHABLE_KEY SERVICE_ROLE_KEY

# Apply the exact committed SQL to the temporary local database as its postgres
# superuser. "supabase start" uses its internal migration runner role, which is
# intentionally not granted membership in agent_gateway_owner.
cat > "$WORK_DIR/mcp-oauth-e2e-extensions.sql" <<'SQL'
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
SQL
echo "Applying isolated SCRAPERCREATOR migrations as local postgres..."
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$WORK_DIR/mcp-oauth-e2e-extensions.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$ROOT_DIR/supabase/migration-templates/agent_continuity_memory.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$ROOT_DIR/supabase/migrations/20261228050000_superbrain_thin_bootstrap.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$ROOT_DIR/supabase/migration-templates/agent_identity_gateway.sql"
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -1 -f "$ROOT_DIR/supabase/migration-templates/agent_shared_brain_api.sql"
export MCP_URL="$API_URL/functions/v1/agent-shared-brain-mcp"

npm --prefix "$ROOT_DIR" install --ignore-scripts --no-package-lock --no-audit --no-fund
npx --prefix "$ROOT_DIR" playwright install --with-deps chromium
npm --prefix "$ROOT_DIR/apps/agent-console" install --ignore-scripts --no-package-lock --no-audit --no-fund

VITE_SUPABASE_URL="$API_URL" \
VITE_SUPABASE_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" \
  npm --prefix "$ROOT_DIR/apps/agent-console" run build

(
  cd "$WORK_DIR"
  supabase functions serve agent-shared-brain-mcp
) >"$WORK_DIR/functions.log" 2>&1 &
FUNCTION_PID=$!

npm --prefix "$ROOT_DIR/apps/agent-console" run preview -- \
  --host 127.0.0.1 --port 3000 --strictPort >"$WORK_DIR/console.log" 2>&1 &
CONSOLE_PID=$!

wait_for_http() {
  local url="$1"
  local expected="$2"
  local description="$3"
  for _ in $(seq 1 90); do
    local status
    status="$(curl -sS -o /dev/null -w '%{http_code}' "$url" || true)"
    if [[ "$status" == "$expected" ]]; then
      echo "Ready: $description"
      return 0
    fi
    sleep 2
  done
  echo "Timed out waiting for $description ($url; expected HTTP $expected)." >&2
  return 1
}

wait_for_http "$API_URL/auth/v1/.well-known/openid-configuration" "200" "Supabase OAuth discovery"
wait_for_http "http://127.0.0.1:3000/login" "200" "Agent sign-in and consent console"

for _ in $(seq 1 90); do
  mcp_status="$(curl -sS -o /dev/null -w '%{http_code}' -X POST \
    -H "apikey: $PUBLISHABLE_KEY" -H "Content-Type: application/json" \
    --data '{}' "$MCP_URL" 2>/dev/null || true)"
  if [[ "$mcp_status" == "401" ]]; then
    echo "Ready: MCP endpoint and protected-resource challenge"
    break
  fi
  sleep 2
done
if [[ "${mcp_status:-}" != "401" ]]; then
  echo "MCP endpoint did not return its expected unauthenticated 401 challenge." >&2
  exit 1
fi

node "$ROOT_DIR/tests/agent-mcp-oauth-e2e.mjs"

echo "PASS: two independent Auth users completed OAuth PKCE consent and accessed the same authenticated MCP shared brain."
